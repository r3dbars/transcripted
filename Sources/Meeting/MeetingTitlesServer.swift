import Darwin
import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif
import Security

/// A short-lived `llama-server` child for on-device meeting titles. Runs the
/// helper binary bundled at `Contents/Helpers/llama-server` on its own port
/// with a per-launch API key, bound to 127.0.0.1 with the web UI off, and the
/// model passed as an already-verified open file. Every request first rechecks
/// that the listener on the port is this child. It is started when the titles
/// queue has work and stopped when the queue empties. It takes the first free
/// port of a small fixed range, so a second copy of the app (a dev build beside
/// the release) gets its own.
final class MeetingTitlesLlamaServer: MeetingTitlesEngineHost, MeetingTitlesEngine, @unchecked Sendable {
    /// Fixed localhost port range for Meeting Titles' short-lived helper.
    static let defaultPorts = 17_893...17_899
    static var defaultPort: Int { defaultPorts.lowerBound }

    struct Configuration: Sendable {
        var helperURL: URL
        /// Tried in order; the first one nothing listens on is used.
        var ports: ClosedRange<Int> = MeetingTitlesLlamaServer.defaultPorts
        /// The app checks its own code signature (nested code included) before
        /// launching the helper. Off only for the lab check that runs a helper
        /// outside an app bundle.
        var requiresBundleSeal = true
        var healthTimeout: Duration = .seconds(180)
        var requestTimeout: TimeInterval = 600
        /// Optional advisory flock path held while the 3.5 GB helper is alive
        /// so `transcripted-mcp` defers background embedding batches instead of
        /// loading both helpers at once. Nil in tests and harnesses.
        var activeLockURL: URL? = nil

        static var bundled: Configuration {
            let lockURL: URL? = AutomatedLaunchEnvironment.isActive()
                ? nil
                : FileManager.default.transcriptedAppSupportRootURL
                    .appendingPathComponent("mcp/embedding-server/app-llm.lock", isDirectory: false)
            return Configuration(
                helperURL: Bundle.main.bundleURL
                    .appendingPathComponent("Contents/Helpers/llama-server", isDirectory: false),
                activeLockURL: lockURL
            )
        }

        init(
            helperURL: URL,
            ports: ClosedRange<Int> = MeetingTitlesLlamaServer.defaultPorts,
            requiresBundleSeal: Bool = true,
            activeLockURL: URL? = nil
        ) {
            self.helperURL = helperURL
            self.ports = ports
            self.requiresBundleSeal = requiresBundleSeal
            self.activeLockURL = activeLockURL
        }

        init(helperURL: URL, port: Int, requiresBundleSeal: Bool = true) {
            self.init(helperURL: helperURL, ports: port...port, requiresBundleSeal: requiresBundleSeal)
        }
    }

    /// The tested flags. `-c 40960` holds the whole transcript of a long
    /// meeting (see `MeetingTitlesFit`); one slot; all layers on the GPU;
    /// `--cache-ram 0` disables the unused 8 GiB prompt cache (requests send
    /// `cache_prompt: false`); `--poll 0` avoids idle CPU spin.
    static func launchArguments(port: Int) -> [String] {
        [
            "-m", "/dev/fd/0",
            "--host", "127.0.0.1",
            "--port", String(port),
            "-c", "40960",
            "-np", "1",
            "-ngl", "99",
            "-fa", "on",
            "--jinja",
            "--no-webui",
            "--cache-ram", "0",
            "--poll", "0",
        ]
    }

    static let apiKeyEnvironmentVariable = "LLAMA_API_KEY"
    static let metalResidencyKeepAliveEnvironmentVariable = "GGML_METAL_RESIDENCY_KEEP_ALIVE_S"
    static let metalResidencyKeepAliveSeconds = "15"

    private let configuration: Configuration
    private let openModel: @Sendable () throws -> FileHandle
    private let lock = NSLock()
    private var process: Process?
    private var apiKey: String?
    /// The port the running child listens on.
    private var port: Int?
    private var activeLockFD: Int32 = -1
    private let session: URLSession
    private var spawnAdmission: (@Sendable () async -> Bool)?

    /// Asked right before the child is spawned, after the bundle check, the
    /// orphan reap and the model's checksum (which can take a while on the
    /// first start). False throws `MeetingTitlesEngineError.deferred` so the
    /// queue tries again later; memory may have filled up in between.
    func setSpawnAdmission(_ admission: (@Sendable () async -> Bool)?) {
        lock.withLock { spawnAdmission = admission }
    }

    init(configuration: Configuration, openModel: @escaping @Sendable () throws -> FileHandle) {
        precondition((1...65_535).contains(configuration.ports.lowerBound)
            && (1...65_535).contains(configuration.ports.upperBound))
        self.configuration = configuration
        self.openModel = openModel
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.requestCachePolicy = .reloadIgnoringLocalCacheData
        sessionConfiguration.urlCache = nil
        sessionConfiguration.httpCookieStorage = nil
        sessionConfiguration.httpShouldSetCookies = false
        sessionConfiguration.urlCredentialStorage = nil
        sessionConfiguration.connectionProxyDictionary = [:]
        session = URLSession(configuration: sessionConfiguration, delegate: NoRedirects(), delegateQueue: nil)
    }

    private func baseURL(port: Int) -> URL { URL(string: "http://127.0.0.1:\(port)")! }

    var isRunning: Bool { lock.withLock { process?.isRunning == true } }

    /// The port the running child listens on (nil when stopped).
    var currentPort: Int? { lock.withLock { process?.isRunning == true ? port : nil } }

    // MARK: - Lifecycle

    func start() async throws -> any MeetingTitlesEngine {
        if let (child, port) = lock.withLock({ process.flatMap { child in port.map { (child, $0) } } }), child.isRunning,
           Self.holdsListeningSocket(pid: child.processIdentifier, port: port) {
            return self
        }
        await stop()
        let helperPath = configuration.helperURL.standardizedFileURL.path
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw MeetingTitlesEngineError.helperMissing
        }
        if configuration.requiresBundleSeal, !Self.bundleSealIsValid() {
            throw MeetingTitlesEngineError.bundleSealInvalid
        }
        let ports = configuration.ports
        await Task.detached(priority: .utility) {
            Self.reapOrphanedHelpers(helperPath: helperPath, ports: ports)
        }.value
        for port in ports where Self.portIsFree(port) {
            do {
                try await launch(helperPath: helperPath, port: port)
                return self
            } catch MeetingTitlesEngineError.launchFailed {
                // Most likely another process took the port first; try the next.
                try Task.checkCancellation()
                continue
            }
        }
        throw MeetingTitlesEngineError.launchFailed
    }

    private func launch(helperPath: String, port: Int) async throws {
        let model = try openModel()
        defer { try? model.close() }
        if let admission = lock.withLock({ spawnAdmission }) {
            guard await admission() else { throw MeetingTitlesEngineError.deferred }
            try Task.checkCancellation()
        }
        guard let key = Self.generateKey() else { throw MeetingTitlesEngineError.launchFailed }

        let child = Process()
        child.executableURL = URL(fileURLWithPath: helperPath)
        child.arguments = Self.launchArguments(port: port)
        var environment = ProcessInfo.processInfo.environment
        environment[Self.apiKeyEnvironmentVariable] = key
        if environment[Self.metalResidencyKeepAliveEnvironmentVariable] == nil {
            environment[Self.metalResidencyKeepAliveEnvironmentVariable] = Self.metalResidencyKeepAliveSeconds
        }
        child.environment = environment
        child.standardInput = model
        // Background work: the person's apps and the window server go first.
        child.qualityOfService = .utility
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        let lockFD = Self.acquireActiveLock(at: configuration.activeLockURL)
        do {
            try child.run()
        } catch {
            Self.releaseActiveLock(lockFD)
            throw MeetingTitlesEngineError.launchFailed
        }
        let previousLockFD: Int32 = lock.withLock {
            let previous = activeLockFD
            process = child
            apiKey = key
            self.port = port
            activeLockFD = lockFD
            return previous
        }
        Self.releaseActiveLock(previousLockFD)
        let spawnedAt = ProcessInfo.processInfo.systemUptime
        do {
            try await waitUntilHealthy(child, port: port)
        } catch {
            await stop()
            throw error
        }
        #if canImport(TranscriptedCore)
        // Local log, numbers only.
        AppLogger.services.info("Titles helper ready", [
            "load_s": String(format: "%.1f", ProcessInfo.processInfo.systemUptime - spawnedAt),
        ])
        #else
        _ = spawnedAt
        #endif
    }

    /// True when nothing holds `port` on 127.0.0.1 right now. Connections
    /// a stopped helper left in TIME_WAIT don't count (the helper binds
    /// with SO_REUSEADDR too); a live listener does. A port that only
    /// looked free just fails the launch, and the next one is tried.
    static func portIsFree(_ port: Int) -> Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var reuse: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }

    deinit {
        session.invalidateAndCancel()
        let fd: Int32 = lock.withLock {
            defer { activeLockFD = -1 }
            return activeLockFD
        }
        Self.releaseActiveLock(fd)
    }

    func stop() async {
        let (child, fd): (Process?, Int32) = lock.withLock {
            defer { process = nil; apiKey = nil; port = nil; activeLockFD = -1 }
            return (process, activeLockFD)
        }
        if let child {
            await Task.detached(priority: .utility) { Self.shutDownNow(child) }.value
        }
        Self.releaseActiveLock(fd)
    }

    /// At launch: the same strict rule as before each start (sole listener
    /// on a titles port, this exact helper binary, adopted by launchd).
    func reapOrphaned() async {
        let helperPath = configuration.helperURL.standardizedFileURL.path
        guard FileManager.default.isExecutableFile(atPath: helperPath), !isRunning else { return }
        let ports = configuration.ports
        await Task.detached(priority: .utility) {
            Self.reapOrphanedHelpers(helperPath: helperPath, ports: ports)
        }.value
    }

    /// Synchronous stop for app termination.
    func stopNow() {
        let (child, fd): (Process?, Int32) = lock.withLock {
            defer { process = nil; apiKey = nil; port = nil; activeLockFD = -1 }
            return (process, activeLockFD)
        }
        Self.shutDownNow(child)
        Self.releaseActiveLock(fd)
    }

    private static func acquireActiveLock(at url: URL?) -> Int32 {
        guard let url else { return -1 }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return -1 }
        for attempt in 0..<3 {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return fd }
            guard errno == EWOULDBLOCK || errno == EINTR, attempt < 2 else { break }
            usleep(5_000)
        }
        close(fd)
        return -1
    }

    private static func releaseActiveLock(_ fd: Int32) {
        guard fd >= 0 else { return }
        _ = flock(fd, LOCK_UN)
        close(fd)
    }

    private func waitUntilHealthy(_ child: Process, port: Int) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + configuration.healthTimeout
        var delay = Duration.milliseconds(100)
        while clock.now < deadline {
            try Task.checkCancellation()
            guard child.isRunning else { throw MeetingTitlesEngineError.launchFailed }
            if await probeHealth(port: port), Self.holdsListeningSocket(pid: child.processIdentifier, port: port) {
                return
            }
            try await Task.sleep(for: delay)
            delay = min(delay * 2, .seconds(1))
        }
        throw MeetingTitlesEngineError.healthTimeout
    }

    private func probeHealth(port: Int) async -> Bool {
        var request = URLRequest(url: baseURL(port: port).appendingPathComponent("health"))
        request.timeoutInterval = 2
        authorize(&request)
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return false }
        return String(decoding: data, as: UTF8.self).contains("ok")
    }

    // MARK: - Requests

    func countTokens(_ text: String) async throws -> Int {
        let body = try JSONSerialization.data(withJSONObject: ["content": text])
        let data = try await post("tokenize", body: body)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = object["tokens"] as? [Any] else { throw MeetingTitlesEngineError.requestFailed }
        return tokens.count
    }

    func chat(body: Data) async throws -> String {
        let data = try await post("v1/chat/completions", body: body)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any] else {
            throw MeetingTitlesEngineError.requestFailed
        }
        return message["content"] as? String ?? ""
    }

    private func post(_ path: String, body: Data) async throws -> Data {
        guard let (child, port) = lock.withLock({ process.flatMap { child in self.port.map { (child, $0) } } }),
              child.isRunning,
              Self.holdsListeningSocket(pid: child.processIdentifier, port: port) else {
            throw MeetingTitlesEngineError.notRunning
        }
        var request = URLRequest(url: baseURL(port: port).appendingPathComponent(path))
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = configuration.requestTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        authorize(&request)
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw MeetingTitlesEngineError.requestFailed }
        return data
    }

    private func authorize(_ request: inout URLRequest) {
        guard let key = lock.withLock({ apiKey }) else { return }
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    // MARK: - Process helpers

    /// 32 bytes from the system CSPRNG, hex. Lives only in memory and in the
    /// child's environment (not argv, so `ps` can't show it).
    static func generateKey() -> String? {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard status == errSecSuccess else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// The whole-bundle signature check runs once per launch.
    private static let sealMemo = SealMemo()

    private final class SealMemo: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Bool?

        func value(_ compute: () -> Bool) -> Bool {
            lock.withLock {
                if let result { return result }
                let computed = compute()
                result = computed
                return computed
            }
        }
    }

    private static func bundleSealIsValid() -> Bool {
        sealMemo.value {
            var code: SecStaticCode?
            guard SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &code) == errSecSuccess,
                  let code else { return false }
            let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
            return SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess
        }
    }

    /// Bounded TERM, then KILL.
    static func shutDownNow(_ child: Process?) {
        guard let child, child.isRunning else { return }
        child.terminate()
        waitForExit(child, timeout: 1)
        guard child.isRunning else { return }
        kill(child.processIdentifier, SIGKILL)
        waitForExit(child, timeout: 0.2)
    }

    private static func waitForExit(_ child: Process, timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while child.isRunning, Date() < deadline { usleep(20_000) }
    }

    /// A titles helper left behind by a crashed app keeps ~3.5 GB. Reap it
    /// only when it is the port's sole listener, runs this exact helper
    /// binary, and launchd has adopted it. Anything else is left alone.
    static func reapOrphanedHelper(helperPath: String, port: Int) {
        reapOrphanedHelpers(helperPath: helperPath, ports: port...port)
    }

    /// Single-pass orphan sweep across `ports`: enumerates all PIDs and each
    /// PID's socket descriptors once instead of once per port.
    static func reapOrphanedHelpers(helperPath: String, ports: ClosedRange<Int>) {
        var listenersByPort: [Int: [pid_t]] = [:]
        for pid in allPIDs() {
            for port in listeningPorts(pid: pid, in: ports) {
                listenersByPort[port, default: []].append(pid)
            }
        }
        let normalizedHelperPath = URL(fileURLWithPath: helperPath).standardizedFileURL.path
        for port in ports {
            let listeners = listenersByPort[port] ?? []
            guard listeners.count == 1, let pid = listeners.first,
                  processPath(pid: pid) == normalizedHelperPath,
                  parentPID(of: pid) == 1 else { continue }
            kill(pid, SIGTERM)
            usleep(300_000)
            if holdsListeningSocket(pid: pid, port: port) { kill(pid, SIGKILL) }
        }
    }

    private static func allPIDs() -> [pid_t] {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 64)
        let count = pids.withUnsafeMutableBufferPointer { buffer in
            proc_listallpids(buffer.baseAddress, Int32(buffer.count * MemoryLayout<pid_t>.stride))
        }
        guard count > 0 else { return [] }
        return Array(pids.prefix(Int(count))).filter { $0 > 0 }
    }

    private static func parentPID(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbi_ppid)
    }

    private static func processPath(pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4_096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        return URL(fileURLWithPath: String(decoding: bytes, as: UTF8.self)).standardizedFileURL.path
    }

    /// True when `pid` holds a TCP socket in LISTEN on `port`. Fails closed.
    static func holdsListeningSocket(pid: pid_t, port: Int) -> Bool {
        !listeningPorts(pid: pid, in: port...port, stopOnFirst: true).isEmpty
    }

    /// TCP ports in `ports` on which `pid` currently holds a LISTEN socket.
    /// Scans `pid`'s descriptor table once. Fails closed (returns empty).
    private static func listeningPorts(pid: pid_t, in ports: ClosedRange<Int>, stopOnFirst: Bool = false) -> Set<Int> {
        let entrySize = MemoryLayout<proc_fdinfo>.stride
        let sized = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard sized > 0 else { return [] }
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(sized) / entrySize)
        guard !descriptors.isEmpty else { return [] }
        let capacity = Int32(descriptors.count * entrySize)
        let written = descriptors.withUnsafeMutableBufferPointer { buffer -> Int32 in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer.baseAddress, capacity)
        }
        guard written > 0 else { return [] }
        let wanted = Int32(MemoryLayout<socket_fdinfo>.stride)
        let usable = min(descriptors.count, Int(written) / entrySize)
        var matched: Set<Int> = []
        for index in 0..<usable where descriptors[index].proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            guard proc_pidfdinfo(pid, descriptors[index].proc_fd, PROC_PIDFDSOCKETINFO, &info, wanted) == wanted,
                  info.psi.soi_kind == SOCKINFO_TCP else { continue }
            let tcp = info.psi.soi_proto.pri_tcp
            guard tcp.tcpsi_state == TSI_S_LISTEN else { continue }
            let listening = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport)))
            if ports.contains(listening) {
                matched.insert(listening)
                if stopOnFirst { return matched }
            }
        }
        return matched
    }
}
