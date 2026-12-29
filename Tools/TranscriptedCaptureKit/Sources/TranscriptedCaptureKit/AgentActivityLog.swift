// AgentActivityLog.swift
//
// Shared source: the app build compiles this same file into its own module
// (scripts/entrypoints/lib/swiftc-app-args.sh), and the MCP helper and the
// CLI get it through TranscriptedCaptureKit. There is one copy.
//
// The local record of what AI tools asked Transcripted for. The MCP helper
// appends one line per tool call; the app reads the newest lines for the
// Agents page ("Claude Code · Searched your captures · 10:42") and clears the
// file on request. It never leaves this Mac: nothing here is analytics, none
// of it is sent anywhere, and the file lives next to the app's other private
// state in Application Support.
//
// What a line holds is deliberately coarse: the time, the tool, the client's
// name from the MCP handshake, how many captures of each kind came back, and
// whether the call failed or was blocked because the source is off. It never
// holds search words, speaker names, meeting titles or filenames, so the log
// can't outlive what it points at in any way that matters.
//
// Format: JSON Lines, one `AgentActivityEntry` per line, oldest first,
// at most `maxEntries` lines and `maxFileBytes` bytes, each line at most
// `maxLineBytes`. Every write takes `agent-activity.lock` (advisory flock),
// rewrites the whole bounded file to an owner-only temp file, and renames it
// into place, so readers never see a half-written file and two helpers can't
// lose each other's lines. Readers skip any line that doesn't parse, is
// oversize or is another format version, and refuse a symlinked or oversize
// file. The lock can wait up to `lockTimeout`, so callers run these on a
// dedicated queue, never the main thread or Swift's cooperative pool.
// Pure Foundation.

import Darwin
import Foundation

/// One tool call. Text fields are cleaned and capped (by characters and by
/// UTF-8 bytes) on construction, so nothing a caller passes can grow a line
/// without bound.
public struct AgentActivityEntry: Codable, Equatable, Sendable {
    /// Lines from format 1 held search words and capture names; readers
    /// skip them, and the next write drops them.
    public static let currentVersion = 2
    public static let maxSummaryLength = 40
    public static let maxClientLength = 60
    /// The capture kinds a line may count. Anything else is dropped.
    public static let knownKinds = ["meeting", "dictation", "writing"]

    public var version: Int
    public var at: Date
    /// `clientInfo.name` from the MCP handshake; nil when the host sent none.
    public var client: String?
    public var tool: String
    /// A coarse note the helper builds itself: a checked `yyyy-MM-dd` day or
    /// range, or a count ("2 words"). Never text an agent typed.
    public var summary: String?
    /// How many captures the reply held; nil for tools that return none.
    public var resultCount: Int?
    /// How many captures of each kind came back, by `knownKinds`.
    public var kinds: [String: Int]
    public var failed: Bool
    /// The call asked for a source that's turned off, so nothing was read.
    public var blocked: Bool

    private enum CodingKeys: String, CodingKey {
        case version = "v"
        case at
        case client
        case tool
        case summary
        case resultCount = "count"
        case kinds
        case failed
        case blocked
    }

    public init(
        at: Date,
        client: String? = nil,
        tool: String,
        summary: String? = nil,
        resultCount: Int? = nil,
        kinds: [String: Int] = [:],
        failed: Bool = false,
        blocked: Bool = false
    ) {
        self.version = Self.currentVersion
        self.at = at
        self.client = AgentActivityText.clean(client, limit: Self.maxClientLength)
        self.tool = AgentActivityText.clean(tool, limit: 40) ?? "unknown"
        self.summary = AgentActivityText.clean(summary, limit: Self.maxSummaryLength)
        self.resultCount = resultCount.map { min(max(0, $0), 1_000_000) }
        var counted: [String: Int] = [:]
        for kind in Self.knownKinds {
            if let count = kinds[kind], count > 0 { counted[kind] = min(count, 1_000_000) }
        }
        self.kinds = counted
        self.failed = failed
        self.blocked = blocked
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
            kinds: (try? container.decodeIfPresent([String: Int].self, forKey: .kinds)) ?? [:],
            failed: try container.decodeIfPresent(Bool.self, forKey: .failed) ?? false,
            blocked: try container.decodeIfPresent(Bool.self, forKey: .blocked) ?? false
        )
        self.version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
    }

    /// The source a tool reads on its own, or nil for tools that span them.
    public static func source(ofTool tool: String) -> String? {
        switch tool {
        case "live_transcript", "list_meetings", "read_meeting", "who_is": return "meeting"
        case "list_dictations", "read_dictation": return "dictation"
        case "list_writing", "read_writing": return "writing"
        default: return nil
        }
    }

    /// True when this call read or returned anything of `kind`.
    public func touches(kind: String) -> Bool {
        (kinds[kind] ?? 0) > 0 || (!blocked && Self.source(ofTool: tool) == kind)
    }
}

enum AgentActivityText {
    /// One line, single spaces, at most `limit` characters and `4 * limit`
    /// UTF-8 bytes (a cut ends in "…"), nil when nothing is left. The byte cap
    /// matters: one character with many combining marks can be any length.
    static func clean(_ text: String?, limit: Int) -> String? {
        guard let text else { return nil }
        let byteLimit = max(4, limit * 4)
        // Never split more than a bounded prefix, whatever a caller sends.
        let bounded = text.utf8.count > byteLimit * 4
            ? String(decoding: text.utf8.prefix(byteLimit * 4), as: UTF8.self)
            : text
        let collapsed = bounded
            .components(separatedBy: .whitespacesAndNewlines.union(.controlCharacters))
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count <= limit, collapsed.utf8.count <= byteLimit { return collapsed }
        var kept = ""
        var bytes = 3 // the "…"
        for character in collapsed {
            let size = character.utf8.count
            guard kept.count < max(1, limit - 1), bytes + size <= byteLimit else { break }
            kept.append(character)
            bytes += size
        }
        return kept.isEmpty ? "…" : kept + "…"
    }
}

public enum AgentActivityLogError: Error, Equatable {
    /// Another process held the lock past the timeout. Callers drop the line.
    case busy
    /// The log or its lock is a symlink or not a regular file.
    case unsafePath
    /// The encoded entry is over `maxLineBytes`; it is dropped, never written.
    case oversizeEntry
    case io(Int32)
}

public enum AgentActivityLog {
    public static let fileName = "agent-activity.jsonl"
    public static let lockFileName = "agent-activity.lock"
    static let tempPrefix = ".agent-activity."
    static let tempSuffix = ".tmp"
    public static let maxEntries = 200
    /// What a rewrite keeps.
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
    /// oversize, or come from another format version are skipped.
    public static func decode(_ data: Data) -> [AgentActivityEntry] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var entries: [AgentActivityEntry] = []
        for line in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
            guard line.count <= maxLineBytes,
                  let entry = try? decoder.decode(AgentActivityEntry.self, from: Data(line)),
                  entry.version == AgentActivityEntry.currentVersion else { continue }
            entries.append(entry)
        }
        return entries
    }

    // MARK: - Write

    /// Appends `entry` and prunes to the newest `maxEntries` lines (and
    /// `maxFileBytes`). Throws `.busy` when the lock can't be had in
    /// `lockTimeout`; the caller drops the line rather than waiting. An entry
    /// that encodes over `maxLineBytes` throws `.oversizeEntry` and the file
    /// is left as it was. A log that can't be read for a passing reason
    /// (permissions, too many open files) is left alone too, never wiped.
    public static func append(
        _ entry: AgentActivityEntry,
        to fileURL: URL,
        maxEntries: Int = AgentActivityLog.maxEntries,
        maxFileBytes: Int = AgentActivityLog.maxFileBytes,
        lockTimeout: TimeInterval = 0.5
    ) throws {
        let line = try encodeLine(entry)
        guard line.count <= maxLineBytes else { throw AgentActivityLogError.oversizeEntry }
        try rewrite(fileURL, lockTimeout: lockTimeout, maxFileBytes: maxFileBytes) { existing in
            var lines = existing
            lines.append(entry)
            if lines.count > maxEntries { lines.removeFirst(lines.count - max(1, maxEntries)) }
            return lines
        }
    }

    /// Drops every entry `shouldRemove` matches, under the lock. Used when
    /// the person turns a source off or deletes its captures.
    public static func removeEntries(
        at fileURL: URL,
        lockTimeout: TimeInterval = 0.5,
        where shouldRemove: (AgentActivityEntry) -> Bool
    ) throws {
        var info = stat()
        guard lstat(fileURL.path, &info) == 0 else { return }
        try rewrite(fileURL, lockTimeout: lockTimeout, createDirectory: false) { existing in
            existing.filter { !shouldRemove($0) }
        }
    }

    /// Deletes the log. A missing file is already clear; a symlink or other
    /// non-regular file there is refused, never unlinked.
    public static func clear(at fileURL: URL, lockTimeout: TimeInterval = 0.5) throws {
        let directory = fileURL.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try withLock(in: directory, timeout: lockTimeout) {
            var info = stat()
            guard lstat(fileURL.path, &info) == 0 else { return }
            guard (info.st_mode & S_IFMT) == S_IFREG else { throw AgentActivityLogError.unsafePath }
            if unlink(fileURL.path) != 0, errno != ENOENT { throw AgentActivityLogError.io(errno) }
            removeOrphanTempFiles(in: directory)
        }
    }

    // MARK: - Read

    /// The newest `limit` entries, newest first (all of them when nil).
    /// A missing, symlinked, unreadable or oversize file reads as empty.
    public static func read(from fileURL: URL, limit: Int? = nil) -> [AgentActivityEntry] {
        guard case .data(let data) = readBounded(fileURL) else { return [] }
        let newestFirst = Array(decode(data).reversed())
        guard let limit else { return newestFirst }
        return Array(newestFirst.prefix(max(0, limit)))
    }

    // MARK: - Files

    enum ReadOutcome {
        case data(Data)
        case missing
        /// A symlink, a non-regular file or over `maxReadBytes`: not ours.
        case foreign
        /// A passing error (permissions, descriptors, I/O).
        case failed(Int32)
    }

    /// Reads through one descriptor opened without following links, so the
    /// checks and the read are about the same file.
    static func readBounded(_ url: URL) -> ReadOutcome {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            let code = errno
            if code == ENOENT { return .missing }
            return code == ELOOP ? .foreign : .failed(code)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return .failed(errno) }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= maxReadBytes else { return .foreign }
        var data = Data(count: Int(info.st_size) + 1)
        var total = 0
        let failure: Int32? = data.withUnsafeMutableBytes { raw -> Int32? in
            while total < raw.count {
                let got = Darwin.read(fd, raw.baseAddress!.advanced(by: total), raw.count - total)
                if got < 0 {
                    if errno == EINTR { continue }
                    return errno
                }
                if got == 0 { break }
                total += got
            }
            return nil
        }
        if let failure { return .failed(failure) }
        // It grew past the cap between fstat and read: not ours to parse.
        guard total <= maxReadBytes else { return .foreign }
        data.count = total
        return .data(data)
    }

    private static func rewrite(
        _ fileURL: URL,
        lockTimeout: TimeInterval,
        createDirectory: Bool = true,
        maxFileBytes: Int = AgentActivityLog.maxFileBytes,
        _ transform: ([AgentActivityEntry]) -> [AgentActivityEntry]
    ) throws {
        let directory = fileURL.deletingLastPathComponent()
        if createDirectory {
            try? FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        try withLock(in: directory, timeout: lockTimeout) {
            removeOrphanTempFiles(in: directory)
            let existing: [AgentActivityEntry]
            switch readBounded(fileURL) {
            case .data(let data): existing = decode(data)
            case .missing: existing = []
            case .foreign:
                // A symlink is refused; an oversize regular file is reset.
                var info = stat()
                if lstat(fileURL.path, &info) == 0, (info.st_mode & S_IFMT) != S_IFREG {
                    throw AgentActivityLogError.unsafePath
                }
                existing = []
            case .failed(let code):
                throw AgentActivityLogError.io(code)
            }
            let lines = transform(existing)
            var encoded = try lines.map { try encodeLine($0) }.filter { $0.count <= maxLineBytes }
            var total = encoded.reduce(0) { $0 + $1.count + 1 }
            while total > maxFileBytes, !encoded.isEmpty {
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

    /// Owner-only temp file, flushed, then renamed, so the log is never half
    /// written and never briefly world-readable.
    private static func replaceFile(at url: URL, with data: Data) throws {
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent("\(tempPrefix)\(UUID().uuidString)\(tempSuffix)", isDirectory: false)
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
        if failure == nil, fsync(fd) != 0 { failure = errno }
        if close(fd) != 0, failure == nil { failure = errno }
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

    /// Temp files are only made under the lock, so any found while holding
    /// it were left by a writer that was killed mid-write.
    private static func removeOrphanTempFiles(in directory: URL) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where name.hasPrefix(tempPrefix) && name.hasSuffix(tempSuffix) {
            unlink(directory.appendingPathComponent(name, isDirectory: false).path)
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
        let attempts = max(1, Int((max(0, timeout) / 0.02).rounded(.up)) + 1)
        var attempt = 0
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw AgentActivityLogError.io(errno) }
            attempt += 1
            guard attempt < attempts else { throw AgentActivityLogError.busy }
            usleep(20_000)
        }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
}
