// AgentActivityLog.swift
//
// SYNCED COPY — byte-identical in Sources/Support/ (the app) and
// Tools/TranscriptedCaptureKit/Sources/TranscriptedCaptureKit/ (the MCP
// helper). `scripts/dev/check-synced-copies.py` enforces it.
//
// The local record of what AI tools asked Transcripted for. The MCP helper
// appends one line per tool call; the app reads the newest lines for the
// Agents page ("Claude Code · Searched “pricing” · 10:42") and clears the
// file on request. It never leaves this Mac: nothing here is analytics, none
// of it is sent anywhere, and the file lives next to the app's other private
// state in Application Support.
//
// Format: JSON Lines, one `AgentActivityEntry` per line, oldest first,
// at most `maxEntries` lines and `maxFileBytes` bytes. Every write takes
// `agent-activity.lock` (advisory flock), rewrites the whole bounded file to
// an owner-only temp file, and renames it into place, so readers never see a
// half-written file and two helpers can't lose each other's lines. Readers
// skip any line that doesn't parse or is oversize, and refuse a symlinked or
// oversize file. Pure Foundation.

import Darwin
import Foundation

/// One tool call. Text fields are cleaned and length-capped on construction,
/// so nothing a caller passes can grow a line without bound.
public struct AgentActivityEntry: Codable, Equatable, Sendable {
    /// A capture the call returned or read. Meetings carry their title;
    /// dictation and writing days carry the day file's name.
    public struct Capture: Codable, Equatable, Sendable {
        public var kind: String
        public var name: String

        public init(kind: String, name: String) {
            self.kind = AgentActivityText.clean(kind, limit: 16) ?? "meeting"
            self.name = AgentActivityText.clean(name, limit: AgentActivityEntry.maxNameLength) ?? "Untitled"
        }
    }

    public static let currentVersion = 1
    public static let maxCaptures = 10
    public static let maxNameLength = 80
    public static let maxSummaryLength = 120
    public static let maxClientLength = 60

    public var version: Int
    public var at: Date
    /// `clientInfo.name` from the MCP handshake; nil when the host sent none.
    public var client: String?
    public var tool: String
    /// A short note on what was asked: the search words, a day, a filename.
    public var summary: String?
    /// How many captures the reply held; nil for tools that return none.
    public var resultCount: Int?
    /// The first `maxCaptures` captures in the reply.
    public var captures: [Capture]
    public var failed: Bool

    private enum CodingKeys: String, CodingKey {
        case version = "v"
        case at
        case client
        case tool
        case summary
        case resultCount = "count"
        case captures
        case failed
    }

    public init(
        at: Date,
        client: String? = nil,
        tool: String,
        summary: String? = nil,
        resultCount: Int? = nil,
        captures: [Capture] = [],
        failed: Bool = false
    ) {
        self.version = Self.currentVersion
        self.at = at
        self.client = AgentActivityText.clean(client, limit: Self.maxClientLength)
        self.tool = AgentActivityText.clean(tool, limit: 40) ?? "unknown"
        self.summary = AgentActivityText.clean(summary, limit: Self.maxSummaryLength)
        self.resultCount = resultCount.map { max(0, $0) }
        self.captures = Array(captures.prefix(Self.maxCaptures))
        self.failed = failed
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let at = try container.decode(Date.self, forKey: .at)
        let tool = try container.decode(String.self, forKey: .tool)
        self.init(
            at: at,
            client: try container.decodeIfPresent(String.self, forKey: .client),
            tool: tool,
            summary: try container.decodeIfPresent(String.self, forKey: .summary),
            resultCount: try container.decodeIfPresent(Int.self, forKey: .resultCount),
            captures: try container.decodeIfPresent([Capture].self, forKey: .captures) ?? [],
            failed: try container.decodeIfPresent(Bool.self, forKey: .failed) ?? false
        )
        self.version = try container.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
    }
}

enum AgentActivityText {
    /// One line, single spaces, at most `limit` characters (a cut ends in "…"),
    /// nil when nothing is left.
    static func clean(_ text: String?, limit: Int) -> String? {
        guard let text else { return nil }
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines.union(.controlCharacters))
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(max(1, limit - 1))) + "…"
    }
}

public enum AgentActivityLogError: Error, Equatable {
    /// Another process held the lock past the timeout. Callers drop the line.
    case busy
    /// The log or its lock is a symlink or not a regular file.
    case unsafePath
    case io(Int32)
}

public enum AgentActivityLog {
    public static let fileName = "agent-activity.jsonl"
    public static let lockFileName = "agent-activity.lock"
    public static let maxEntries = 200
    /// What a rewrite keeps; entries are small, so this only bites a flood of
    /// long names.
    public static let maxFileBytes = 256 * 1024
    /// What a reader accepts; a bigger file is not ours.
    public static let maxReadBytes = 1024 * 1024
    public static let maxLineBytes = 8 * 1024

    public static func fileURL(supportRoot: URL) -> URL {
        supportRoot.appendingPathComponent(fileName, isDirectory: false)
    }

    // MARK: - Codec

    static func encodeLine(_ entry: AgentActivityEntry) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(entry)
    }

    /// Entries in file order (oldest first). Lines that don't parse, are
    /// oversize, or come from a newer format are skipped.
    public static func decode(_ data: Data) -> [AgentActivityEntry] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var entries: [AgentActivityEntry] = []
        for line in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
            guard line.count <= maxLineBytes,
                  let entry = try? decoder.decode(AgentActivityEntry.self, from: Data(line)),
                  entry.version <= AgentActivityEntry.currentVersion else { continue }
            entries.append(entry)
        }
        return entries
    }

    // MARK: - Write

    /// Appends `entry` and prunes to the newest `maxEntries` lines (and
    /// `maxFileBytes`). Throws `.busy` when the lock can't be had in
    /// `lockTimeout`; the caller drops the line rather than waiting.
    public static func append(
        _ entry: AgentActivityEntry,
        to fileURL: URL,
        maxEntries: Int = AgentActivityLog.maxEntries,
        lockTimeout: TimeInterval = 0.5
    ) throws {
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try withLock(in: directory, timeout: lockTimeout) {
            try requireRegularOrMissing(fileURL)
            var lines = (try? readBounded(fileURL)).map(decode) ?? []
            lines.append(entry)
            if lines.count > maxEntries { lines.removeFirst(lines.count - max(1, maxEntries)) }
            var encoded = try lines.map { try encodeLine($0) }
            var total = encoded.reduce(0) { $0 + $1.count + 1 }
            while total > maxFileBytes, encoded.count > 1 {
                total -= encoded.removeFirst().count + 1
            }
            var out = Data()
            out.reserveCapacity(total)
            for line in encoded {
                out.append(line)
                out.append(UInt8(ascii: "\n"))
            }
            try replaceFile(at: fileURL, with: out)
        }
    }

    /// Deletes the log. A missing file is already clear.
    public static func clear(at fileURL: URL, lockTimeout: TimeInterval = 0.5) throws {
        let directory = fileURL.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try withLock(in: directory, timeout: lockTimeout) {
            var info = stat()
            guard lstat(fileURL.path, &info) == 0 else { return }
            if unlink(fileURL.path) != 0, errno != ENOENT { throw AgentActivityLogError.io(errno) }
        }
    }

    // MARK: - Read

    /// The newest `limit` entries, newest first (all of them when nil).
    /// A missing, symlinked or oversize file reads as empty.
    public static func read(from fileURL: URL, limit: Int? = nil) -> [AgentActivityEntry] {
        guard let data = try? readBounded(fileURL) else { return [] }
        let newestFirst = Array(decode(data).reversed())
        guard let limit else { return newestFirst }
        return Array(newestFirst.prefix(max(0, limit)))
    }

    // MARK: - Files

    private static func requireRegularOrMissing(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw AgentActivityLogError.unsafePath }
    }

    private static func readBounded(_ url: URL) throws -> Data {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size <= maxReadBytes else {
            throw AgentActivityLogError.unsafePath
        }
        return try Data(contentsOf: url)
    }

    /// Owner-only temp file, then rename, so the log is never half written
    /// and never briefly world-readable.
    private static func replaceFile(at url: URL, with data: Data) throws {
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".agent-activity.\(UUID().uuidString).tmp", isDirectory: false)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw AgentActivityLogError.io(errno) }
        var failure: Int32?
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    failure = errno
                    return
                }
                offset += written
            }
        }
        close(fd)
        if let failure {
            unlink(temp.path)
            throw AgentActivityLogError.io(failure)
        }
        if rename(temp.path, url.path) != 0 {
            let code = errno
            unlink(temp.path)
            throw AgentActivityLogError.io(code)
        }
    }

    private static func withLock<T>(
        in directory: URL,
        timeout: TimeInterval,
        _ body: () throws -> T
    ) throws -> T {
        let lockPath = directory.appendingPathComponent(lockFileName, isDirectory: false).path
        let fd = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw errno == ELOOP ? AgentActivityLogError.unsafePath : AgentActivityLogError.io(errno)
        }
        defer { close(fd) }
        let deadline = Date().addingTimeInterval(max(0, timeout))
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw AgentActivityLogError.io(errno) }
            guard Date() < deadline else { throw AgentActivityLogError.busy }
            usleep(20_000)
        }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
}
