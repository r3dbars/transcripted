import Foundation
import Security

/// Parsed response from a dictation smart-cleanup completion request.
struct DictationSmartCleanupCompletion: Sendable, Equatable {
    let content: String
    let predictedTokensPerSecond: Double?
    let promptMs: Double?
}

/// Failures from the dictation smart-cleanup local `llama-server` host.
enum DictationSmartCleanupServerError: Error, Equatable, Sendable {
    case helperMissing, bundleSealInvalid, launchFailed, healthTimeout, notRunning, requestFailed, timedOut
}

/// Abstract local inference host for Hybrid Smart Dictation Cleanup.
protocol DictationSmartCleanupEngine: Sendable {
    var isWarm: Bool { get }
    func ensureWarm() async throws
    func prewarm(body: Data) async
    func complete(body: Data, timeout: TimeInterval) async throws -> DictationSmartCleanupCompletion
    func stop() async
    func stopNow()
    func reapOrphaned() async
}

/// Short-lived `llama-server` child for dictation smart cleanup. Mirrors
/// `MeetingTitlesLlamaServer`'s security boundary: bundled helper, bundle seal,
/// CSPRNG `LLAMA_API_KEY` via env, `127.0.0.1` loopback with web UI off,
/// verified model via `/dev/fd/0`, PID+socket ownership check per request,
/// ephemeral no-redirect `URLSession`, orphan reaping, and TERM -> KILL stop.
final class DictationSmartCleanupLlamaServer: DictationSmartCleanupEngine, @unchecked Sendable {
    /// Separate localhost port range from Meeting Titles (17893...17899).
    static let defaultPorts = 17_900...17_906
    static var defaultPort: Int { defaultPorts.lowerBound }
    static let apiKeyEnvironmentVariable = "LLAMA_API_KEY"
    /// Upper bound for `--cache-ram`. Every request shares one fixed system and
    /// few-shot prefix (about 750 tokens, tens of MiB of KV state) and each
    /// utterance is new, so a larger prompt cache only piles up saved states
    /// that never match again. 256 MiB still holds several full 2,048-token
    /// states, so the prefix keeps hitting.
    static let promptCacheRAMCapMiB = 256

    struct Configuration: Sendable {
        var helperURL: URL
        var ports: ClosedRange<Int> = DictationSmartCleanupLlamaServer.defaultPorts
        var requiresBundleSeal = true
        var healthTimeout: Duration = .seconds(45)
        var prewarmTimeout: TimeInterval = 15
        var cacheRAMMiB: Int

        static var bundled: Configuration {
            Configuration(helperURL: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/llama-server", isDirectory: false))
        }

        init(
            helperURL: URL,
            ports: ClosedRange<Int> = DictationSmartCleanupLlamaServer.defaultPorts,
            requiresBundleSeal: Bool = true,
            cacheRAMMiB: Int = min(
                DictationSmartCleanupAdmission.cacheRAMMiB(physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory),
                DictationSmartCleanupLlamaServer.promptCacheRAMCapMiB
            )
        ) {
            self.helperURL = helperURL; self.ports = ports
            self.requiresBundleSeal = requiresBundleSeal; self.cacheRAMMiB = cacheRAMMiB
        }
    }

    static func launchArguments(port: Int, cacheRAMMiB: Int) -> [String] {
        [
            "-m", "/dev/fd/0", "--host", "127.0.0.1", "--port", String(port),
            "-c", "2048", "-np", "1", "-ngl", "99", "-fa", "on", "--jinja",
            "--no-webui", "--poll", "0", "--cache-reuse", "256",
            "--cache-ram", String(cacheRAMMiB), "--spec-type", "ngram-simple",
            "--spec-ngram-simple-size-n", "3", "--spec-draft-n-max", "32",
        ]
    }

    struct ProcessSlotState {
        var process: Process?
        var apiKey: String?
        var port: Int?
        var isHealthy = false
        var generation: UInt64 = 0

        mutating func beginGeneration() -> UInt64 {
            generation &+= 1
            return generation
        }

        mutating func install(process: Process, apiKey: String, port: Int, expectedGeneration: UInt64) -> Bool {
            guard generation == expectedGeneration else { return false }
            self.process = process
            self.apiKey = apiKey
            self.port = port
            self.isHealthy = false
            return true
        }

        mutating func markHealthy(process: Process, expectedGeneration: UInt64) -> Bool {
            guard generation == expectedGeneration, self.process === process, process.isRunning else { return false }
            isHealthy = true
            return true
        }

        /// Clears active process state only when `expectedGeneration` still matches
        /// (and, if `failedChild` is provided, only when it is still the registered process).
        /// Always returns `failedChild` if non-nil so a failed child never leaks.
        mutating func detachProcessOnly(expectedGeneration: UInt64, failedChild: Process? = nil) -> Process? {
            if generation == expectedGeneration, (failedChild == nil || process === failedChild) {
                isHealthy = false
                apiKey = nil
                port = nil
                let current = process
                process = nil
                return current ?? failedChild
            }
            return failedChild
        }

        mutating func detachForStop() -> Process? {
            generation &+= 1
            isHealthy = false
            apiKey = nil
            port = nil
            let current = process
            process = nil
            return current
        }
    }

    private let configuration: Configuration
    private let openModel: @Sendable () throws -> FileHandle
    private let lock = NSLock()
    private var slot = ProcessSlotState()
    private var startupTask: (id: UInt64, task: Task<Void, Error>)?
    private let session: URLSession

    init(configuration: Configuration, openModel: @escaping @Sendable () throws -> FileHandle) {
        precondition((1...65_535).contains(configuration.ports.lowerBound) && (1...65_535).contains(configuration.ports.upperBound))
        self.configuration = configuration; self.openModel = openModel
        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData; cfg.urlCache = nil
        cfg.httpCookieStorage = nil; cfg.httpShouldSetCookies = false
        cfg.urlCredentialStorage = nil; cfg.connectionProxyDictionary = [:]
        session = URLSession(configuration: cfg, delegate: NoRedirects(), delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    var isWarm: Bool { lock.withLock { slot.isHealthy && slot.process?.isRunning == true } }
    var currentPort: Int? { lock.withLock { slot.isHealthy && slot.process?.isRunning == true ? slot.port : nil } }

    // MARK: - Lifecycle

    func ensureWarm() async throws {
        if hasHealthyListener() { return }
        let task: Task<Void, Error> = lock.withLock {
            if let existing = startupTask { return existing.task }
            let startGeneration = slot.beginGeneration()
            let created = Task.detached(priority: .utility) { [weak self] in
                guard let self else { throw CancellationError() }
                defer {
                    self.lock.withLock {
                        if self.startupTask?.id == startGeneration { self.startupTask = nil }
                    }
                }
                try await self.startProcess(expectedGeneration: startGeneration)
            }
            startupTask = (id: startGeneration, task: created)
            return created
        }
        try await task.value
    }

    private func startProcess(expectedGeneration: UInt64) async throws {
        if hasHealthyListener() { return }
        await stopProcessOnly(expectedGeneration: expectedGeneration)
        try checkGeneration(expectedGeneration)
        let helperPath = configuration.helperURL.standardizedFileURL.path
        guard FileManager.default.isExecutableFile(atPath: helperPath) else { throw DictationSmartCleanupServerError.helperMissing }
        if configuration.requiresBundleSeal, !Self.bundleSealIsValid() { throw DictationSmartCleanupServerError.bundleSealInvalid }
        let ports = configuration.ports
        await Task.detached(priority: .utility) { Self.reapOrphanedHelpers(helperPath: helperPath, ports: ports) }.value
        try checkGeneration(expectedGeneration)
        for port in ports where Self.portIsFree(port) {
            do { try await launch(helperPath: helperPath, port: port, expectedGeneration: expectedGeneration); return }
            catch DictationSmartCleanupServerError.launchFailed { try checkGeneration(expectedGeneration); continue }
        }
        throw DictationSmartCleanupServerError.launchFailed
    }

    private func launch(helperPath: String, port: Int, expectedGeneration: UInt64) async throws {
        let model = try openModel()
        var modelClosed = false
        defer { if !modelClosed { try? model.close() } }
        guard let key = Self.generateKey() else { throw DictationSmartCleanupServerError.launchFailed }
        try checkGeneration(expectedGeneration)

        let child = Process()
        child.executableURL = URL(fileURLWithPath: helperPath)
        child.arguments = Self.launchArguments(port: port, cacheRAMMiB: configuration.cacheRAMMiB)
        var environment = ProcessInfo.processInfo.environment
        environment[Self.apiKeyEnvironmentVariable] = key
        child.environment = environment
        child.standardInput = model; child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
        do { try child.run() } catch { throw DictationSmartCleanupServerError.launchFailed }
        try? model.close()
        modelClosed = true

        let accepted: Bool = lock.withLock {
            slot.install(process: child, apiKey: key, port: port, expectedGeneration: expectedGeneration)
        }
        guard accepted else { Self.shutDownNow(child); throw CancellationError() }

        do {
            try await waitUntilHealthy(child, port: port, expectedGeneration: expectedGeneration)
            let marked: Bool = lock.withLock {
                slot.markHealthy(process: child, expectedGeneration: expectedGeneration)
            }
            if !marked { throw CancellationError() }
        } catch {
            await stopProcessOnly(expectedGeneration: expectedGeneration, failedChild: child)
            throw error
        }
    }

    func stop() async {
        let (inFlight, child) = detachStateForStop()
        inFlight?.cancel()
        guard let child else { return }
        await Task.detached(priority: .utility) { Self.shutDownNow(child) }.value
    }

    func stopNow() {
        let (inFlight, child) = detachStateForStop()
        inFlight?.cancel()
        Self.shutDownNow(child)
    }

    func reapOrphaned() async {
        let helperPath = configuration.helperURL.standardizedFileURL.path
        guard FileManager.default.isExecutableFile(atPath: helperPath), !isWarm else { return }
        let ports = configuration.ports
        await Task.detached(priority: .utility) { Self.reapOrphanedHelpers(helperPath: helperPath, ports: ports) }.value
    }

    // MARK: - Requests

    func prewarm(body: Data) async {
        guard isWarm else { return }
        _ = try? await post("v1/chat/completions", body: body, timeout: configuration.prewarmTimeout)
    }

    func complete(body: Data, timeout: TimeInterval) async throws -> DictationSmartCleanupCompletion {
        let data = try await post("v1/chat/completions", body: body, timeout: timeout)
        return try Self.parseCompletion(from: data)
    }

    static func parseCompletion(from data: Data) throws -> DictationSmartCleanupCompletion {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any] else {
            throw DictationSmartCleanupServerError.requestFailed
        }
        let timings = object["timings"] as? [String: Any]
        return DictationSmartCleanupCompletion(
            content: message["content"] as? String ?? "",
            predictedTokensPerSecond: doubleValue(timings?["predicted_per_second"]),
            promptMs: doubleValue(timings?["prompt_ms"])
        )
    }

    private func post(_ path: String, body: Data, timeout: TimeInterval) async throws -> Data {
        guard let (child, port, key) = runningCredentials(requireHealthy: true),
              child.isRunning, Self.holdsListeningSocket(pid: child.processIdentifier, port: port),
              let base = URL(string: "http://127.0.0.1:\(port)") else { throw DictationSmartCleanupServerError.notRunning }
        let boundedTimeout = max(0.05, timeout)
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = "POST"; request.httpBody = body; request.timeoutInterval = boundedTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")

        let session = self.session
        let (data, response) = try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
            group.addTask { try await session.data(for: request) }
            group.addTask { try await Task.sleep(for: .seconds(boundedTimeout)); throw DictationSmartCleanupServerError.timedOut }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw DictationSmartCleanupServerError.requestFailed }
            return first
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw DictationSmartCleanupServerError.requestFailed }
        return data
    }

    // MARK: - Health & Helpers

    private func detachStateForStop() -> (Task<Void, Error>?, Process?) {
        lock.withLock {
            let pending = startupTask?.task
            startupTask = nil
            return (pending, slot.detachForStop())
        }
    }

    private func stopProcessOnly(expectedGeneration: UInt64, failedChild: Process? = nil) async {
        let child: Process? = lock.withLock {
            slot.detachProcessOnly(expectedGeneration: expectedGeneration, failedChild: failedChild)
        }
        guard let child else { return }
        await Task.detached(priority: .utility) { Self.shutDownNow(child) }.value
    }

    private func checkGeneration(_ expectedGeneration: UInt64) throws {
        try Task.checkCancellation()
        if !lock.withLock({ slot.generation == expectedGeneration }) { throw CancellationError() }
    }

    private func hasHealthyListener() -> Bool {
        guard let (child, port, _) = runningCredentials(requireHealthy: true), child.isRunning else { return false }
        return Self.holdsListeningSocket(pid: child.processIdentifier, port: port)
    }

    private func runningCredentials(requireHealthy: Bool) -> (Process, Int, String)? {
        lock.withLock {
            if requireHealthy && !slot.isHealthy { return nil }
            guard let child = slot.process, let port = slot.port, let key = slot.apiKey else { return nil }
            return (child, port, key)
        }
    }

    private func waitUntilHealthy(_ child: Process, port: Int, expectedGeneration: UInt64) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + configuration.healthTimeout
        var delay = Duration.milliseconds(100)
        while clock.now < deadline {
            try checkGeneration(expectedGeneration)
            guard child.isRunning else { throw DictationSmartCleanupServerError.launchFailed }
            if Self.holdsListeningSocket(pid: child.processIdentifier, port: port),
               await probeHealth(port: port),
               Self.holdsListeningSocket(pid: child.processIdentifier, port: port)
            {
                return
            }
            try await Task.sleep(for: delay)
            delay = min(delay * 2, .seconds(1))
        }
        throw DictationSmartCleanupServerError.healthTimeout
    }

    private func probeHealth(port: Int) async -> Bool {
        guard let (_, _, key) = runningCredentials(requireHealthy: false),
              let base = URL(string: "http://127.0.0.1:\(port)") else { return false }
        var request = URLRequest(url: base.appendingPathComponent("health"))
        request.timeoutInterval = 2
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return false }
        return String(decoding: data, as: UTF8.self).contains("ok")
    }

    private static func doubleValue(_ raw: Any?) -> Double? {
        if let value = raw as? Double { return value.isFinite ? value : nil }
        if let value = raw as? NSNumber { let d = value.doubleValue; return d.isFinite ? d : nil }
        return nil
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) { completionHandler(nil) }
    }

    // MARK: - Security & Process Controls

    static func generateKey() -> String? {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status: OSStatus = bytes.withUnsafeMutableBytes { buffer in
            guard let baseAddress = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, 32, baseAddress)
        }
        guard status == errSecSuccess else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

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

    static func portIsFree(_ port: Int) -> Bool {
        guard (1...65_535).contains(port) else { return false }
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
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

    static func reapOrphanedHelper(helperPath: String, port: Int) {
        reapOrphanedHelpers(helperPath: helperPath, ports: port...port)
    }

    private static func reapOrphanedHelpers(helperPath: String, ports: ClosedRange<Int>) {
        // Fast path: if every port is already free, skip all proc_* enumeration.
        let occupiedPorts = ports.filter { !portIsFree($0) }
        guard !occupiedPorts.isEmpty else { return }

        let expectedPath = URL(fileURLWithPath: helperPath).standardizedFileURL.path
        let pids = allPIDs()
        // Filter by parent PID (init/launchd) and executable path before inspecting sockets.
        let orphanCandidates = pids.filter {
            parentPID(of: $0) == 1 && processPath(pid: $0) == expectedPath
        }
        guard !orphanCandidates.isEmpty else { return }

        for port in occupiedPorts {
            let matching = orphanCandidates.filter { holdsListeningSocket(pid: $0, port: port) }
            guard matching.count == 1, let pid = matching.first else { continue }
            guard !pids.contains(where: { $0 != pid && holdsListeningSocket(pid: $0, port: port) }) else { continue }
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

    static func holdsListeningSocket(pid: pid_t, port: Int) -> Bool {
        let entrySize = MemoryLayout<proc_fdinfo>.stride
        let sized = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard sized > 0 else { return false }
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(sized) / entrySize)
        guard !descriptors.isEmpty else { return false }
        let written = descriptors.withUnsafeMutableBufferPointer { buffer -> Int32 in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer.baseAddress, Int32(buffer.count * entrySize))
        }
        guard written > 0 else { return false }
        let wanted = Int32(MemoryLayout<socket_fdinfo>.stride)
        let usable = min(descriptors.count, Int(written) / entrySize)
        for index in 0..<usable where descriptors[index].proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            guard proc_pidfdinfo(pid, descriptors[index].proc_fd, PROC_PIDFDSOCKETINFO, &info, wanted) == wanted,
                  info.psi.soi_kind == SOCKINFO_TCP else { continue }
            let tcp = info.psi.soi_proto.pri_tcp
            guard tcp.tcpsi_state == TSI_S_LISTEN else { continue }
            let listening = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport))
            if Int(listening) == port { return true }
        }
        return false
    }
}
