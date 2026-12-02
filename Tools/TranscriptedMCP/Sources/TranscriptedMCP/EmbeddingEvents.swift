import Darwin
import Foundation

/// A small kqueue wrapper for the supervisor and the guard: they sleep in
/// the kernel until a signal, a process exit, a change to a watched file,
/// output from the server or their one timer, so a quiet supervisor causes
/// no wakeups of its own.
final class EmbeddingEventQueue {
    /// What a watched file or folder is, for the supervisor.
    enum Watched: Equatable {
        /// The verified model: deleted, replaced, renamed or written to.
        case model
        /// The program file the server runs: same.
        case program
        /// The `embedding-server` folder: an entry was added, removed or
        /// renamed (state.json is only ever written by rename or removed).
        case records
    }

    enum Event: Equatable {
        case signal(Int32)
        case processExit(Int32)
        case changed(Watched)
        /// The descriptor has something to read (or reached end of file).
        case readable(Int32)
        case timer
    }

    private let descriptor: Int32
    private var watched: [Int32: Watched] = [:]
    private static let timerIdentifier: UInt = 1

    init?() {
        descriptor = kqueue()
        guard descriptor >= 0 else { return nil }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
    }

    deinit { close(descriptor) }

    /// Ignores the signal's default action and reports it as an event.
    func watchSignal(_ signalNumber: Int32) {
        signal(signalNumber, SIG_IGN)
        register(ident: UInt(signalNumber), filter: EVFILT_SIGNAL, flags: EV_ADD, fflags: 0, data: 0)
    }

    /// False when the process is already gone.
    @discardableResult
    func watchExit(_ pid: Int32) -> Bool {
        register(ident: UInt(pid), filter: EVFILT_PROC, flags: EV_ADD | EV_ONESHOT, fflags: NOTE_EXIT, data: 0)
    }

    /// Reports the file (or folder) behind `fileDescriptor` being deleted,
    /// renamed, replaced (its last link removed) or written to; for a
    /// folder, "written to" is an entry added, removed or renamed.
    @discardableResult
    func watchFile(_ fileDescriptor: Int32, as kind: Watched) -> Bool {
        let fflags = UInt32(NOTE_DELETE | NOTE_WRITE | NOTE_EXTEND | NOTE_RENAME | NOTE_REVOKE | NOTE_LINK)
        guard register(ident: UInt(fileDescriptor), filter: EVFILT_VNODE, flags: EV_ADD | EV_CLEAR,
                       fflags: fflags, data: 0) else { return false }
        watched[fileDescriptor] = kind
        return true
    }

    @discardableResult
    func watchReadable(_ fileDescriptor: Int32) -> Bool {
        register(ident: UInt(fileDescriptor), filter: EVFILT_READ, flags: EV_ADD, fflags: 0, data: 0)
    }

    /// Fires once after `seconds` of continuous (sleep-inclusive) time;
    /// setting it again replaces it.
    func setTimer(seconds: TimeInterval) {
        let milliseconds = Int(min(max(seconds, 0.001), 86_400) * 1_000)
        register(
            ident: Self.timerIdentifier,
            filter: EVFILT_TIMER,
            flags: EV_ADD | EV_ONESHOT,
            fflags: UInt32(NOTE_MACH_CONTINUOUS_TIME),
            data: max(1, milliseconds)
        )
    }

    /// Blocks until at least one event (or the timeout, when given).
    func wait(timeout: TimeInterval?) -> [Event] {
        var received = Array(repeating: kevent(), count: 8)
        let capacity = Int32(received.count)
        let count: Int32
        if let timeout {
            var wait = timespec(embeddingSeconds: timeout)
            count = kevent(descriptor, nil, 0, &received, capacity, &wait)
        } else {
            count = kevent(descriptor, nil, 0, &received, capacity, nil)
        }
        guard count > 0 else { return [] }
        return received.prefix(Int(count)).compactMap { event in
            switch Int32(event.filter) {
            case EVFILT_SIGNAL: return .signal(Int32(event.ident))
            case EVFILT_PROC: return .processExit(Int32(event.ident))
            case EVFILT_VNODE: return watched[Int32(event.ident)].map { .changed($0) }
            case EVFILT_READ: return .readable(Int32(event.ident))
            case EVFILT_TIMER: return .timer
            default: return nil
            }
        }
    }

    @discardableResult
    private func register(ident: UInt, filter: Int32, flags: Int32, fflags: UInt32, data: Int) -> Bool {
        var change = kevent(
            ident: ident, filter: Int16(filter), flags: UInt16(flags),
            fflags: fflags, data: data, udata: nil
        )
        return kevent(descriptor, &change, 1, nil, 0, nil) == 0
    }
}

/// Watches the server's stderr for one fixed phrase and keeps nothing
/// else: only the bytes that could start the phrase across a chunk
/// boundary are carried over, and they are dropped once it is found.
struct EmbeddingOutputScanner {
    private let marker: [UInt8]
    private var tail: [UInt8] = []
    private(set) var found = false

    init(marker: String) { self.marker = Array(marker.utf8) }

    mutating func feed<Bytes: Collection>(_ bytes: Bytes) where Bytes.Element == UInt8 {
        guard !found, !marker.isEmpty else { return }
        let window = tail + bytes
        if window.count >= marker.count {
            for start in 0...(window.count - marker.count) where window[start] == marker[0] {
                if window[start..<(start + marker.count)].elementsEqual(marker) {
                    found = true
                    tail = []
                    return
                }
            }
        }
        tail = Array(window.suffix(marker.count - 1))
    }
}

/// When the supervisor should stop the idle server.
enum EmbeddingIdleDecision: Equatable {
    case stop
    case checkAgain(after: TimeInterval)
}

enum EmbeddingIdlePolicy {
    /// `lastUsed` is the `last-used` file's time (wall clock, written by
    /// clients). `unchangedFor` is how long, on the supervisor's monotonic
    /// clock, that time has not moved: it stops a server whose idle window
    /// would otherwise stretch when the wall clock is set back.
    static func decide(now: Date, lastUsed: Date?, unchangedFor: TimeInterval, idle: TimeInterval) -> EmbeddingIdleDecision {
        decide(now: now, lastUsed: lastUsed, lastQueryUsed: lastUsed, unchangedFor: unchangedFor, idle: idle, backgroundIdle: idle)
    }

    /// Separate query and background-indexing windows: an interactive search
    /// query keeps the server warm for `idle` (3 min on <32 GB, 10 min on
    /// 32 GB+), while background document indexing alone only lingers for
    /// `min(backgroundIdle, idle)` (60 s in production).
    static func decide(
        now: Date,
        lastUsed: Date?,
        lastQueryUsed: Date?,
        unchangedFor: TimeInterval,
        idle: TimeInterval,
        backgroundIdle: TimeInterval
    ) -> EmbeddingIdleDecision {
        guard let lastUsed else { return .stop }
        let effectiveBackgroundIdle = min(backgroundIdle, idle)

        let bgElapsed = now.timeIntervalSince(lastUsed)
        let bgRemaining = bgElapsed < 0 ? effectiveBackgroundIdle : effectiveBackgroundIdle - bgElapsed

        let queryRemaining: TimeInterval
        if let lastQueryUsed {
            let queryElapsed = now.timeIntervalSince(lastQueryUsed)
            queryRemaining = queryElapsed < 0 ? idle : idle - queryElapsed
        } else {
            queryRemaining = 0
        }

        let wallRemaining = max(bgRemaining, queryRemaining)
        if wallRemaining <= 0 { return .stop }

        let monotonicLimit = queryRemaining > bgRemaining ? idle : effectiveBackgroundIdle
        if unchangedFor >= monotonicLimit { return .stop }

        return .checkAgain(after: max(0.001, min(wallRemaining, monotonicLimit - unchangedFor)))
    }
}

/// A plain blocking GET /health over a loopback socket, for the supervisor
/// while it waits for the server (no URLSession threads in that process).
enum EmbeddingHealthProbe {
    static func isHealthy(port: Int, key: String, timeout: TimeInterval) -> Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var limit = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return false }
        let request = "GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(key)\r\nConnection: close\r\n\r\n"
        let sent = request.utf8CString.withUnsafeBufferPointer { buffer in
            send(descriptor, buffer.baseAddress, buffer.count - 1, 0)
        }
        guard sent == request.utf8.count else { return false }
        var response = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 2_048)
        while response.count < 16_384 {
            let count = recv(descriptor, &chunk, chunk.count, 0)
            guard count > 0 else { break }
            response.append(contentsOf: chunk.prefix(count))
        }
        let text = String(decoding: response, as: UTF8.self)
        guard text.hasPrefix("HTTP/1.1 200") || text.hasPrefix("HTTP/1.0 200"),
              let bodyStart = text.range(of: "\r\n\r\n") else { return false }
        return text[bodyStart.upperBound...].contains("ok")
    }
}
