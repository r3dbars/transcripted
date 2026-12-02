import Darwin
import Foundation

/// Size and modification time of a file, used to tell "the same program
/// file" from an updated one without hashing it.
struct EmbeddingFileStamp: Codable, Equatable, Sendable {
    var size: Int64
    var modifiedNanoseconds: Int64

    /// Regular files only; a symlink or a folder has no stamp.
    static func of(_ url: URL) -> EmbeddingFileStamp? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return EmbeddingFileStamp(info)
    }

    init(size: Int64, modifiedNanoseconds: Int64) {
        self.size = size
        self.modifiedNanoseconds = modifiedNanoseconds
    }

    init(_ info: stat) {
        size = Int64(info.st_size)
        modifiedNanoseconds = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
    }
}

/// What `state.json` records about the one shared server.
struct EmbeddingServerState: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable {
        /// A supervisor was launched and has not reported a healthy server yet.
        case starting
        /// The server answers on `port` with `key`.
        case ready
    }

    var version = 1
    var phase: Phase
    var supervisor: EmbeddingProcessStamp
    /// Wall-clock time the launch began, to spot a supervisor stuck starting.
    var startedAt: Date
    var server: EmbeddingProcessStamp?
    var port: Int?
    var key: String?
    /// The program file the server runs. A client reuses the server only
    /// for the same program file and model.
    var program: EmbeddingFileStamp?
    /// SHA-256 of the model the server loaded (the pin). Never the prompt
    /// version: prompts are each client's own business, so helpers of
    /// different versions share one server.
    var modelSHA256: String?
}

/// A start failure remembered against one program file (size + mtime).
/// "Too old" and a rejected signature are decided positively and hold until
/// the program file changes. Anything else (`startFailed`: exits with no
/// "too old" sign, crashes, health timeouts) holds only after
/// `EmbeddingFailurePolicy.attempts` in a row, and then only for
/// `EmbeddingFailurePolicy.retryAfter`.
struct EmbeddingRememberedFailure: Codable, Equatable, Sendable {
    enum Reason: String, Codable, Sendable {
        case cannotLoadModel
        case signatureRejected
        case startFailed
    }

    var program: EmbeddingFileStamp
    var reason: Reason
    /// `startFailed` only: failures in a row, and when the last one was.
    var count: Int?
    var at: Date?

    init(program: EmbeddingFileStamp, reason: Reason, count: Int? = nil, at: Date? = nil) {
        self.program = program
        self.reason = reason
        self.count = count
        self.at = at
    }

    /// Plain sentence for `status`. No paths.
    var sentence: String {
        switch reason {
        case .cannotLoadModel:
            return "The search program on this Mac is too old to load the search model. Updating Transcripted fixes this."
        case .signatureRejected:
            return "The search program failed its code signature check, so it was not run."
        case .startFailed:
            return "The search program could not start. Transcripted will try again in a few minutes."
        }
    }

    /// Whether this failure stops a start of `program` at `now`.
    func blocks(program current: EmbeddingFileStamp?, now: Date) -> Bool {
        guard let current, current == program else { return false }
        switch reason {
        case .cannotLoadModel, .signatureRejected:
            return true
        case .startFailed:
            guard (count ?? 0) >= EmbeddingFailurePolicy.attempts, let at else { return false }
            return EmbeddingFailurePolicy.isRecent(at, now: now)
        }
    }

    /// The `startFailed` record after one more failure at `now`.
    static func startFailed(after previous: EmbeddingRememberedFailure?, program: EmbeddingFileStamp,
                            now: Date) -> EmbeddingRememberedFailure {
        var count = 1
        if let previous, previous.reason == .startFailed, previous.program == program,
           let at = previous.at, EmbeddingFailurePolicy.isRecent(at, now: now) {
            count = (previous.count ?? 0) + 1
        }
        return EmbeddingRememberedFailure(program: program, reason: .startFailed, count: count, at: now)
    }
}

enum EmbeddingFailurePolicy {
    /// Failed starts in a row before calls stop trying.
    static let attempts = 3
    /// How long they then stop trying, and how far apart failures may be to
    /// count as "in a row".
    static let retryAfter: TimeInterval = 15 * 60

    /// A time in the future (the clock was set back) is not recent, so a
    /// wrong clock can only shorten the pause.
    static func isRecent(_ date: Date, now: Date) -> Bool {
        let age = now.timeIntervalSince(date)
        return age >= 0 && age < retryAfter
    }
}

/// "The model file on disk failed its hash", keyed on that file's size and
/// mtime. The helper never deletes the model (the app owns it); the user
/// is told how to fetch it again, and a new file clears this.
struct EmbeddingModelFailure: Codable, Equatable, Sendable {
    var model: EmbeddingFileStamp

    static let sentence = "The search model on this Mac failed its check. Transcripted downloads it again the next time the app opens."
}

enum EmbeddingStateError: Error, Equatable {
    case unsafeDirectory
    case lockUnavailable
    case lockTimedOut
    case writeFailed
}

enum EmbeddingStateRead: Equatable {
    case missing
    /// Present but not trustworthy (wrong owner, mode, type or contents).
    case invalid
    case valid(EmbeddingServerState)

    var state: EmbeddingServerState? {
        if case .valid(let state) = self { return state }
        return nil
    }
}

/// Owner-only files in `mcp/embedding-server/`: the folder is 0700, every
/// file 0600, nothing is followed through a symlink, and a file with any
/// group or other permission bit is ignored rather than trusted.
final class EmbeddingStateStore: @unchecked Sendable {
    let layout: EmbeddingLayout

    init(layout: EmbeddingLayout) {
        self.layout = layout
    }

    // MARK: - Folder

    /// Creates `mcp/` (when missing) and `mcp/embedding-server/` and checks
    /// the latter is a real folder owned by this user with mode 0700.
    func prepareDirectory() throws {
        try Self.ownedDirectory(layout.mcpDirectory, tighten: false)
        try Self.ownedDirectory(layout.serverDirectory, tighten: true)
    }

    private static func ownedDirectory(_ url: URL, tighten: Bool) throws {
        let path = url.path
        if mkdir(path, 0o700) != 0, errno != EEXIST { throw EmbeddingStateError.unsafeDirectory }
        var info = stat()
        guard lstat(path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid() else { throw EmbeddingStateError.unsafeDirectory }
        if tighten, info.st_mode & 0o777 != 0o700 {
            guard chmod(path, 0o700) == 0 else { throw EmbeddingStateError.unsafeDirectory }
        }
    }

    // MARK: - Lock

    /// Runs `body` holding an exclusive `flock` on `lock`. Each call opens its
    /// own descriptor, so two callers in one process exclude each other too.
    func withLock<T>(timeout: TimeInterval, _ body: () throws -> T) throws -> T {
        let descriptor = try openLock()
        defer { close(descriptor) }
        let deadline = Self.uptime() + timeout
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw EmbeddingStateError.lockUnavailable }
            guard Self.uptime() < deadline else { throw EmbeddingStateError.lockTimedOut }
            usleep(5_000)
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    /// The same, but waits with `Task.sleep` instead of blocking a thread.
    func withLock<T>(timeout: TimeInterval, _ body: () throws -> T) async throws -> T {
        let descriptor = try openLock()
        defer { close(descriptor) }
        let deadline = Self.uptime() + timeout
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw EmbeddingStateError.lockUnavailable }
            guard Self.uptime() < deadline else { throw EmbeddingStateError.lockTimedOut }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    /// Monotonic seconds: a wall clock set back cannot stretch a lock wait.
    private static func uptime() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func openLock() throws -> Int32 {
        try prepareDirectory()
        let descriptor = open(layout.lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw EmbeddingStateError.lockUnavailable }
        if !Self.isOwnerOnlyRegularFile(descriptor) {
            fchmod(descriptor, 0o600)
            guard Self.isOwnerOnlyRegularFile(descriptor) else {
                close(descriptor)
                throw EmbeddingStateError.lockUnavailable
            }
        }
        return descriptor
    }

    // MARK: - State

    func readState() -> EmbeddingStateRead {
        guard let data = Self.readOwnerOnly(layout.stateURL, limit: 16_384) else {
            return FileManager.default.fileExists(atPath: layout.stateURL.path) || Self.isSymlink(layout.stateURL)
                ? .invalid : .missing
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let state = try? decoder.decode(EmbeddingServerState.self, from: data), state.version == 1 else {
            return .invalid
        }
        return .valid(state)
    }

    func writeState(_ state: EmbeddingServerState) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        try Self.writeOwnerOnly(try encoder.encode(state), to: layout.stateURL)
    }

    func removeState() {
        unlink(layout.stateURL.path)
    }

    // MARK: - Markers

    /// Sets the file's modification time to `date` (now when nil), creating
    /// it when missing. Clients touch `last-used` on every call.
    func touchLastUsed(at date: Date? = nil) {
        Self.touch(layout.lastUsedURL, at: date)
    }

    func lastUsed() -> Date? {
        Self.modificationDate(of: layout.lastUsedURL)
    }

    /// Touched only by interactive search queries (`embedQuery`), so background
    /// indexing does not extend the full query idle window.
    func touchLastQueryUsed(at date: Date? = nil) {
        Self.touch(layout.lastQueryUsedURL, at: date)
    }

    func lastQueryUsed() -> Date? {
        Self.modificationDate(of: layout.lastQueryUsedURL)
    }

    /// True while the app holds an exclusive advisory flock on `app-llm.lock`
    /// (for example while the 3.5 GB Meeting Titles helper is running).
    func isAppLLMActive() -> Bool {
        let fd = open(layout.appLLMLockURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) != 0 {
            return errno == EWOULDBLOCK
        }
        _ = flock(fd, LOCK_UN)
        return false
    }

    private static func modificationDate(of url: URL) -> Date? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
            + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000)
    }

    func touchWanted() {
        Self.touch(layout.wantedURL, at: nil)
    }

    // MARK: - Remembered failure

    func readFailure() -> EmbeddingRememberedFailure? {
        guard let data = Self.readOwnerOnly(layout.failureURL, limit: 4_096) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(EmbeddingRememberedFailure.self, from: data)
    }

    func rememberFailure(_ failure: EmbeddingRememberedFailure) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(failure) else { return }
        try? Self.writeOwnerOnly(data, to: layout.failureURL)
    }

    func clearFailure() {
        unlink(layout.failureURL.path)
    }

    func readModelFailure() -> EmbeddingModelFailure? {
        guard let data = Self.readOwnerOnly(layout.modelFailureURL, limit: 1_024) else { return nil }
        return try? JSONDecoder().decode(EmbeddingModelFailure.self, from: data)
    }

    func rememberModelFailure(_ failure: EmbeddingModelFailure) {
        guard let data = try? JSONEncoder().encode(failure) else { return }
        try? Self.writeOwnerOnly(data, to: layout.modelFailureURL)
    }

    func clearModelFailure() {
        unlink(layout.modelFailureURL.path)
    }

    // MARK: - File helpers

    private static func touch(_ url: URL, at date: Date?) {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        if let date {
            let seconds = date.timeIntervalSince1970
            let whole = floor(seconds)
            var times = [
                timeval(tv_sec: Int(whole), tv_usec: Int32((seconds - whole) * 1_000_000)),
                timeval(tv_sec: Int(whole), tv_usec: Int32((seconds - whole) * 1_000_000)),
            ]
            futimes(descriptor, &times)
        } else {
            futimes(descriptor, nil)
        }
    }

    private static func isSymlink(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK
    }

    private static func isOwnerOnlyRegularFile(_ descriptor: Int32) -> Bool {
        var info = stat()
        return fstat(descriptor, &info) == 0
            && info.st_mode & S_IFMT == S_IFREG
            && info.st_uid == getuid()
            && info.st_mode & 0o077 == 0
    }

    /// Contents of a regular, owner-only (no group/other bits) file owned by
    /// this user, opened without following symlinks. Nil otherwise.
    static func readOwnerOnly(_ url: URL, limit: Int) -> Data? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, isOwnerOnlyRegularFile(descriptor),
              info.st_size >= 0, Int(info.st_size) <= limit else { return nil }
        var data = Data(count: Int(info.st_size))
        let count = data.withUnsafeMutableBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return 0 }
            return pread(descriptor, base, buffer.count, 0)
        }
        guard count == Int(info.st_size) else { return nil }
        return data
    }

    /// Writes to a fresh 0600 temp file in the same folder, then renames it
    /// over the target, so readers see the old file or the new one, whole.
    static func writeOwnerOnly(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(getpid()).\(UInt32.random(in: 0...UInt32.max))")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw EmbeddingStateError.writeFailed }
        var ok = fchmod(descriptor, 0o600) == 0
        if ok {
            ok = data.withUnsafeBytes { buffer -> Bool in
                guard let base = buffer.baseAddress else { return buffer.isEmpty }
                return write(descriptor, base, buffer.count) == buffer.count
            }
        }
        close(descriptor)
        guard ok, rename(temporary.path, url.path) == 0 else {
            unlink(temporary.path)
            throw EmbeddingStateError.writeFailed
        }
    }
}
