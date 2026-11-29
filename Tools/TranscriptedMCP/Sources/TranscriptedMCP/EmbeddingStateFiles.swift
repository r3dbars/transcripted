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
        return EmbeddingFileStamp(
            size: Int64(info.st_size),
            modifiedNanoseconds: Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
        )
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
    var program: EmbeddingFileStamp?
    var identity: String?
}

/// A failure that will not fix itself until the program file changes.
struct EmbeddingRememberedFailure: Codable, Equatable, Sendable {
    enum Reason: String, Codable, Sendable {
        case cannotLoadModel
        case signatureRejected
    }

    var program: EmbeddingFileStamp
    var reason: Reason

    /// Plain sentence for `status`. No paths.
    var sentence: String {
        switch reason {
        case .cannotLoadModel:
            return "The search program on this Mac is too old to load the search model. Updating Transcripted fixes this."
        case .signatureRejected:
            return "The search program failed its code signature check, so it was not run."
        }
    }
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
        let deadline = Date().addingTimeInterval(timeout)
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw EmbeddingStateError.lockUnavailable }
            guard Date() < deadline else { throw EmbeddingStateError.lockTimedOut }
            usleep(5_000)
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    /// The same, but waits with `Task.sleep` instead of blocking a thread.
    func withLock<T>(timeout: TimeInterval, _ body: () throws -> T) async throws -> T {
        let descriptor = try openLock()
        defer { close(descriptor) }
        let deadline = Date().addingTimeInterval(timeout)
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw EmbeddingStateError.lockUnavailable }
            guard Date() < deadline else { throw EmbeddingStateError.lockTimedOut }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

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
        var info = stat()
        guard lstat(layout.lastUsedURL.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
            + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000)
    }

    func touchWanted() {
        Self.touch(layout.wantedURL, at: nil)
    }

    // MARK: - Remembered failure

    func readFailure() -> EmbeddingRememberedFailure? {
        guard let data = Self.readOwnerOnly(layout.failureURL, limit: 4_096) else { return nil }
        return try? JSONDecoder().decode(EmbeddingRememberedFailure.self, from: data)
    }

    func rememberFailure(_ failure: EmbeddingRememberedFailure) {
        guard let data = try? JSONEncoder().encode(failure) else { return }
        try? Self.writeOwnerOnly(data, to: layout.failureURL)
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
