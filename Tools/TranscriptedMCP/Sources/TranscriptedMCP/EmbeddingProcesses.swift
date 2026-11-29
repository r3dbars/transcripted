import Darwin
import Foundation
import Security

/// A process named by pid plus its kernel start time, so a recycled pid is
/// never mistaken for the process that was recorded.
struct EmbeddingProcessStamp: Codable, Equatable, Sendable {
    var pid: Int32
    var startSeconds: Int64
    var startMicroseconds: Int64

    var token: String { "\(pid):\(startSeconds):\(startMicroseconds)" }

    init(pid: Int32, startSeconds: Int64, startMicroseconds: Int64) {
        self.pid = pid
        self.startSeconds = startSeconds
        self.startMicroseconds = startMicroseconds
    }

    init?(token: String) {
        let parts = token.split(separator: ":").map(String.init)
        guard parts.count == 3, let pid = Int32(parts[0]), pid > 1,
              let seconds = Int64(parts[1]), let micros = Int64(parts[2]) else { return nil }
        self.init(pid: pid, startSeconds: seconds, startMicroseconds: micros)
    }
}

/// Answers "is this recorded process still the one that was recorded".
protocol EmbeddingProcessProbing: Sendable {
    func isAlive(_ stamp: EmbeddingProcessStamp) -> Bool
    func isListening(pid: Int32, port: Int) -> Bool
}

struct EmbeddingSystemProbe: EmbeddingProcessProbing {
    func isAlive(_ stamp: EmbeddingProcessStamp) -> Bool { EmbeddingProcesses.isAlive(stamp) }
    func isListening(pid: Int32, port: Int) -> Bool { EmbeddingProcesses.holdsListeningSocket(pid: pid, port: port) }
}

struct EmbeddingSpawnRequest {
    var executable: String
    /// Not including argv[0], which is always `executable`.
    var arguments: [String]
    var environment: [String: String]
    /// Descriptor to become the child's stdin (else /dev/null).
    var standardInput: Int32?
    /// Descriptor to become the child's stdout (else /dev/null).
    var standardOutput: Int32?
    /// Descriptor to become the child's stderr (else /dev/null).
    var standardError: Int32? = nil
    var newSession = false
    var startSuspended = false
}

enum EmbeddingProcessError: Error, Equatable {
    case spawnFailed(Int32)
}

enum EmbeddingProcesses {
    // MARK: - Identity

    /// Nil when the pid is gone, a zombie, or another user's.
    static func stamp(of pid: Int32) -> EmbeddingProcessStamp? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_status != UInt32(SZOMB),
              info.pbi_uid == getuid() else { return nil }
        return EmbeddingProcessStamp(
            pid: pid,
            startSeconds: Int64(info.pbi_start_tvsec),
            startMicroseconds: Int64(info.pbi_start_tvusec)
        )
    }

    static func isAlive(_ stamp: EmbeddingProcessStamp) -> Bool {
        self.stamp(of: stamp.pid) == stamp
    }

    static func parentPID(of pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Int32(info.pbi_ppid)
    }

    /// The kernel's path of the running executable (symlinks resolved).
    static func executablePath(of pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    /// This process's own executable, as the kernel resolved it at exec.
    /// Unlike argv[0] it does not depend on the working directory or on how
    /// the helper was invoked (relative path, symlink, PATH lookup).
    static func currentExecutablePath() -> String? {
        executablePath(of: getpid())
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func allPIDs() -> [Int32] {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 64)
        let count = pids.withUnsafeMutableBufferPointer { buffer in
            proc_listallpids(buffer.baseAddress, Int32(buffer.count * MemoryLayout<pid_t>.stride))
        }
        guard count > 0 else { return [] }
        return Array(pids.prefix(Int(count))).filter { $0 > 1 }
    }

    /// Servers running exactly this program file that launchd has adopted
    /// (their supervisor is gone) and that belong to this user. The program
    /// file under `mcp/` is used for nothing else, so these are ours.
    static func orphanedServers(programPath: String) -> [EmbeddingProcessStamp] {
        guard let wanted = realPath(programPath) else { return [] }
        return allPIDs().compactMap { pid in
            guard parentPID(of: pid) == 1, executablePath(of: pid) == wanted else { return nil }
            return stamp(of: pid)
        }
    }

    /// True when `pid` holds a TCP socket in LISTEN on `port`. Fails closed.
    static func holdsListeningSocket(pid: Int32, port: Int) -> Bool {
        let entrySize = MemoryLayout<proc_fdinfo>.stride
        let sized = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard sized > 0 else { return false }
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(sized) / entrySize)
        guard !descriptors.isEmpty else { return false }
        let capacity = Int32(descriptors.count * entrySize)
        let written = descriptors.withUnsafeMutableBufferPointer { buffer -> Int32 in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer.baseAddress, capacity)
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

    // MARK: - Ports and keys

    /// A loopback port the kernel picked from its (randomized) ephemeral
    /// range and that nothing held a moment ago. A port taken in between
    /// makes the server exit early; the supervisor tells that apart from a
    /// model it cannot load and tries another port.
    static func freeLoopbackPort() -> Int? {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return nil }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        guard named == 0 else { return nil }
        let port = Int(UInt16(bigEndian: address.sin_port))
        return port > 0 ? port : nil
    }

    static func portIsHeldByAnyone(_ port: Int) -> Bool {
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
        return result != 0
    }

    /// 32 bytes from the system CSPRNG, hex. Lives in the supervisor's
    /// memory, the server's environment and the owner-only state file.
    static func generateKey() -> String? {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard status == errSecSuccess else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Spawning

    /// posix_spawn with every descriptor closed except 0, 1 and 2
    /// (`POSIX_SPAWN_CLOEXEC_DEFAULT`), so a child never inherits the MCP
    /// stdio pipes, a held lock or the parent's sockets. Signals start at
    /// their defaults with nothing blocked.
    static func spawn(_ request: EmbeddingSpawnRequest) throws -> Int32 {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var flags = Int32(POSIX_SPAWN_CLOEXEC_DEFAULT) | Int32(POSIX_SPAWN_SETSIGDEF) | Int32(POSIX_SPAWN_SETSIGMASK)
        if request.newSession { flags |= Int32(POSIX_SPAWN_SETSID) }
        if request.startSuspended { flags |= Int32(POSIX_SPAWN_START_SUSPENDED) }
        posix_spawnattr_setflags(&attributes, Int16(truncatingIfNeeded: flags))
        var everySignal = ~sigset_t(0)
        var noSignal = sigset_t(0)
        posix_spawnattr_setsigdefault(&attributes, &everySignal)
        posix_spawnattr_setsigmask(&attributes, &noSignal)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        if let input = request.standardInput {
            posix_spawn_file_actions_adddup2(&actions, input, 0)
        } else {
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        }
        if let output = request.standardOutput {
            posix_spawn_file_actions_adddup2(&actions, output, 1)
        } else {
            posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        }
        if let error = request.standardError {
            posix_spawn_file_actions_adddup2(&actions, error, 2)
        } else {
            posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        }

        let argv = ([request.executable] + request.arguments).map { strdup($0) }
        let envp = request.environment.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") }
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var argvPointers: [UnsafeMutablePointer<CChar>?] = argv + [nil]
        var envPointers: [UnsafeMutablePointer<CChar>?] = envp + [nil]
        var pid: pid_t = 0
        let status = posix_spawn(&pid, request.executable, &actions, &attributes, &argvPointers, &envPointers)
        guard status == 0, pid > 0 else { throw EmbeddingProcessError.spawnFailed(status) }
        return pid
    }

    /// Reaps a child as soon as it exits, so a finished supervisor never
    /// lingers as a zombie under a long-lived helper.
    static func reapWhenExited(_ pid: Int32) {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .utility))
        reaperSources.insert(source, pid: pid)
        source.setEventHandler {
            var status: Int32 = 0
            _ = waitpid(pid, &status, WNOHANG)
            source.cancel()
            reaperSources.remove(pid: pid)
        }
        source.resume()
        // It may have exited before the source was armed.
        var status: Int32 = 0
        if waitpid(pid, &status, WNOHANG) == pid {
            source.cancel()
            reaperSources.remove(pid: pid)
        }
    }

    private static let reaperSources = ReaperSources()

    private final class ReaperSources: @unchecked Sendable {
        private let lock = NSLock()
        private var sources: [Int32: DispatchSourceProcess] = [:]
        func insert(_ source: DispatchSourceProcess, pid: Int32) { lock.withLock { sources[pid] = source } }
        func remove(pid: Int32) { _ = lock.withLock { sources.removeValue(forKey: pid) } }
    }

    // MARK: - Stopping

    /// Waits for `pid` to exit, without polling. True when it has exited.
    static func waitForExit(pid: Int32, timeout: TimeInterval) -> Bool {
        let queue = kqueue()
        guard queue >= 0 else { return false }
        defer { close(queue) }
        var change = kevent(
            ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
            fflags: NOTE_EXIT, data: 0, udata: nil
        )
        var event = kevent()
        var wait = timespec(embeddingSeconds: timeout)
        let count = kevent(queue, &change, 1, &event, 1, &wait)
        if count < 0 { return errno == ESRCH }
        if count == 0 { return false }
        if event.flags & UInt16(EV_ERROR) != 0 { return event.data == Int(ESRCH) }
        return true
    }

    /// SIGTERM (plus SIGCONT, in case it was started suspended), then
    /// SIGKILL after `grace`. Only signals the process the stamp names.
    /// Reaps it when it is this process's child.
    static func stop(_ stamp: EmbeddingProcessStamp, grace: TimeInterval) {
        guard isAlive(stamp) else {
            reapIfChild(stamp.pid)
            return
        }
        kill(stamp.pid, SIGTERM)
        kill(stamp.pid, SIGCONT)
        if !exitedOrZombie(stamp, within: grace), isAlive(stamp) {
            kill(stamp.pid, SIGKILL)
            _ = exitedOrZombie(stamp, within: 1)
        }
        reapIfChild(stamp.pid)
    }

    private static func exitedOrZombie(_ stamp: EmbeddingProcessStamp, within timeout: TimeInterval) -> Bool {
        if waitForExit(pid: stamp.pid, timeout: timeout) { return true }
        return !isAlive(stamp)
    }

    static func reapIfChild(_ pid: Int32) {
        var status: Int32 = 0
        _ = waitpid(pid, &status, WNOHANG)
    }
}

extension timespec {
    init(embeddingSeconds seconds: TimeInterval) {
        let clamped = max(0, seconds)
        let whole = floor(clamped)
        self.init(tv_sec: Int(whole), tv_nsec: Int((clamped - whole) * 1_000_000_000))
    }
}
