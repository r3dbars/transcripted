import Darwin
import Foundation

/// Compiled into the app as well as CaptureKit. Live text never enters a
/// capture directory, the Markdown parser, or either search index.
public enum LiveTranscriptAccess {
    public static let captionsKey = "notchIslandShowsLiveTranscript"
    public static let sharingKey = "shareLiveMeetingTranscriptWithAgents"
    static let folder = "LiveMeetings.noindex"

    /// Missing source settings mean all sources are enabled. A damaged or
    /// unreadable configuration is not permission to share live speech.
    static func recordedMeetingsEnabled(_ root: URL) -> Bool? {
        struct Sources: Decodable { let meetings: Bool? }
        let url = root.appendingPathComponent("mcp-search-config.json")
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return errno == ENOENT ? true : nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= 65_536,
              let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                .read(upToCount: Int(info.st_size)), data.count == info.st_size,
              let sources = try? JSONDecoder().decode(Sources.self, from: data) else { return nil }
        return sources.meetings ?? true
    }
}

struct LiveTranscriptSnapshot: Codable {
    enum Status: String, Codable { case recording, transcribing, final }
    let sessionID: UUID
    let consent: UUID
    var status = Status.recording
    var updatedAt = Date()
    var length = 0
    var tentative = ""
    var filename: String?
    var captureID: UUID?
}

/// All operations below the private directory are relative to its open
/// descriptor. Never follow a link or truncate a pre-existing file.
final class LiveTranscriptDirectory {
    private let fd: Int32
    enum Failure: Error { case unavailable }

    init(_ root: URL, create: Bool) throws {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let parent = open(root.path, flags)
        guard parent >= 0 else { throw Failure.unavailable }
        defer { close(parent) }
        if create, mkdirat(parent, LiveTranscriptAccess.folder, 0o700) != 0, errno != EEXIST {
            throw Failure.unavailable
        }
        let directory = openat(parent, LiveTranscriptAccess.folder, flags)
        guard directory >= 0 else { throw Failure.unavailable }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & 0o777 == 0o700 else {
            close(directory)
            throw Failure.unavailable
        }
        fd = directory
    }

    deinit { close(fd) }

    func file(_ name: String, flags: Int32 = O_RDONLY) throws -> FileHandle {
        let descriptor = openat(fd, name, flags | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else { throw Failure.unavailable }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o600 else {
            close(descriptor)
            throw Failure.unavailable
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    func load<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        let handle = try file(name)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: 65_537), data.count <= 65_536 else {
            throw Failure.unavailable
        }
        return try JSONDecoder().decode(type, from: data)
    }

    func replace(_ value: some Encodable, name: String, stem: String) throws {
        let temporary = stem + ".tmp"
        let handle = try file(temporary, flags: O_WRONLY | O_CREAT | O_EXCL)
        defer { remove(temporary) }
        try handle.write(contentsOf: JSONEncoder().encode(value))
        try handle.close()
        guard renameat(fd, temporary, fd, name) == 0 else { throw Failure.unavailable }
    }

    func remove(_ name: String) {
        unlinkat(fd, name, 0)
    }

    func erase(_ stem: String) {
        for suffix in [".json", ".txt", ".tmp", ".lease"] { remove(stem + suffix) }
    }
}

/// Single serial writer. An exclusive lease lives as long as each shared
/// session. The kernel releases it on crash, but not during silence or sleep.
public final class LiveTranscriptWriter {
    private let root: URL
    private var directory: LiveTranscriptDirectory?
    private struct Session {
        let lease: FileHandle
        var snapshot: LiveTranscriptSnapshot
    }
    private var sessions: [UUID: Session] = [:]
    private var completed: [UUID] = []

    public init(supportRoot: URL) { root = supportRoot }

    deinit {
        for session in sessions.values { try? session.lease.close() }
    }

    private func storage() throws -> LiveTranscriptDirectory {
        if let directory { return directory }
        let opened = try LiveTranscriptDirectory(root, create: true)
        directory = opened
        return opened
    }

    /// Called even when sharing is off. Leave other running app instances
    /// alone and only unlink the exact artifacts of an abandoned UUID.
    public func sweepAbandoned() {
        let folder = root.appendingPathComponent(LiveTranscriptAccess.folder)
        guard let directory = try? LiveTranscriptDirectory(root, create: false),
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names where name.hasSuffix(".lease") {
            let stem = String(name.dropLast(6))
            guard UUID(uuidString: stem)?.uuidString == stem,
                  let lease = try? directory.file(name) else { continue }
            defer { try? lease.close() }
            if flock(lease.fileDescriptor, LOCK_SH | LOCK_NB) == 0 { directory.erase(stem) }
        }
    }

    public func begin(sessionID: UUID, consent: UUID) throws {
        let directory = try storage()
        let stem = sessionID.uuidString
        let lease = try directory.file(stem + ".lease", flags: O_RDWR | O_CREAT | O_EXCL | O_EXLOCK)
        let snapshot = LiveTranscriptSnapshot(sessionID: sessionID, consent: consent)
        sessions[sessionID] = Session(lease: lease, snapshot: snapshot)
        do {
            try directory.replace(sessionID, name: "current", stem: stem)
            guard LiveTranscriptAccess.recordedMeetingsEnabled(root) != nil else { throw LiveTranscriptDirectory.Failure.unavailable }
            try directory.file(stem + ".txt", flags: O_WRONLY | O_CREAT | O_EXCL).close()
            try directory.replace(snapshot, name: stem + ".json", stem: stem)
        } catch {
            discard(sessionID: sessionID)
            throw error
        }
    }

    /// Commit only the new turns. The small atomic snapshot publishes the
    /// readable byte boundary and replaceable drafts together.
    public func append(sessionID: UUID, text: String, tentative: String) throws {
        guard var snapshot = sessions[sessionID]?.snapshot, snapshot.status == .recording else { return }
        let stem = sessionID.uuidString
        do {
            guard LiveTranscriptAccess.recordedMeetingsEnabled(root) != nil else { throw LiveTranscriptDirectory.Failure.unavailable }
            if !text.isEmpty {
                let handle = try storage().file(stem + ".txt", flags: O_WRONLY | O_APPEND)
                let bytes = Self.completeLines(text)
                try handle.write(contentsOf: bytes)
                try handle.close()
                snapshot.length += bytes.count
            }
            snapshot.tentative = String(decoding: tentative.utf8.prefix(8_192), as: UTF8.self)
            snapshot.updatedAt = Date()
            try publish(snapshot)
        } catch {
            discard(sessionID: sessionID)
            throw error
        }
    }

    /// Pages stop at line boundaries. Even an unexpectedly long recognizer
    /// result must fit, without breaking a Unicode scalar.
    private static func completeLines(_ text: String) -> Data {
        var data = Data(text.utf8)
        if data.last != 10 { data.append(10) }
        guard data.count > 16_384 else { return data }
        var result = Data()
        var column = 0
        for byte in data {
            if column >= 16_384 && byte & 0xc0 != 0x80 && byte != 10 {
                result.append(10)
                column = 0
            }
            result.append(byte)
            column = byte == 10 ? 0 : column + 1
        }
        return result
    }

    public func finish(sessionID: UUID) throws {
        guard var snapshot = sessions[sessionID]?.snapshot, snapshot.status == .recording else { return }
        snapshot.status = .transcribing
        try publish(snapshot)
    }

    public func complete(sessionID: UUID, filename: String, captureID: UUID) throws {
        guard var snapshot = sessions[sessionID]?.snapshot, snapshot.status != .final else { return }
        snapshot.status = .final
        snapshot.updatedAt = Date()
        snapshot.filename = filename
        snapshot.captureID = captureID
        snapshot.tentative = ""
        try publish(snapshot)
        directory?.remove(sessionID.uuidString + ".txt")
        completed.append(sessionID)
        if completed.count > 16 { discard(sessionID: completed.removeFirst()) }
    }

    private func publish(_ snapshot: LiveTranscriptSnapshot) throws {
        let stem = snapshot.sessionID.uuidString
        do {
            try storage().replace(snapshot, name: stem + ".json", stem: stem)
            sessions[snapshot.sessionID]?.snapshot = snapshot
        } catch {
            discard(sessionID: snapshot.sessionID)
            throw error
        }
    }

    public func discard(sessionID: UUID) {
        guard let session = sessions.removeValue(forKey: sessionID) else { return }
        directory?.erase(sessionID.uuidString)
        try? session.lease.close()
    }

    public func revoke() {
        for id in Array(sessions.keys) { discard(sessionID: id) }
        completed.removeAll()
    }
}
