// RecentMeetingMetadataCache.swift
// A small SQLite-backed index for the Home capture list.
//
// The Home list used to re-read and re-parse every meeting transcript (full
// Markdown read + frontmatter parse + speaker-label regex) on
// every refresh, which does not scale to a large library. This cache stores the
// already-derived row metadata keyed by transcript path and validated by the
// transcript modification time and size. On a warm refresh the
// scanner reads the row straight from SQLite (a few cheap `stat`s, no file
// content reads); on a miss or when the on-disk file changed it falls back to the
// normal parse and repopulates the row.
//
// The cache stores only the content-derived fields. Retained-audio attachments
// are still resolved live by `MeetingAudioArchiveResolver` on every refresh —
// that is a cheap directory probe, and it already has its own invalidation path
// (`HomeCaptureRefreshObserver`) for background WAV→M4A recompression and renames.

import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// File-identity stamp used to decide whether a cached row is still valid.
/// Both values come from `stat`-level metadata, never from reading content.
struct RecentMeetingCacheStamp: Equatable, Sendable {
    let transcriptModified: Double
    let transcriptSize: Int64
}

/// The exact content-derived fields a Home meeting row needs, minus the live
/// audio attachment.
struct CachedRecentMeetingMetadata: Codable, Sendable {
    let title: String
    let displayDate: Date
    let startDate: Date?
    let endDate: Date?
    /// `nil` means speakers are ready; otherwise the needs-review label count.
    let speakerNeedsReviewCount: Int?
    let hasAudioHealth: Bool
    let audioHealthMicBoostOutcome: String?
    var systemAudioSignalVerified: Bool? = nil
    // Required on decode: pre-verification cache payloads must miss once, so
    // unchanged saved files are reparsed instead of hiding their warning.
    var signalVerificationSchemaVersion: Int = 1
    // Required on decode too (non-optional): payloads written before the Home
    // search learned speaker names miss once and get reparsed, instead of
    // leaving those meetings unfindable by name.
    var speakerNames: [String] = []
    // Required on decode too: payloads written before the Meetings row
    // learned which voices were on the mic miss once and reparse, so a named
    // mic voice isn't listed next to "You".
    var micVoices: [String] = []
    // Required on decode too: payloads written before rows showed the speech
    // model (and imports were listed by import time) miss once and reparse.
    var transcriptionEngine: String = ""
    var importedAt: Date? = nil
    // Starring rewrites the file, so its stamp changes. The separate required
    // identity schema marker below invalidates older payloads once.
    var isStarred: Bool? = nil
    // Required schema marker invalidates older cache rows once so stable
    // identity comes from disk before a saved-row mutation is offered.
    var captureIdentitySchemaVersion: Int = 1
    var captureID: UUID? = nil
    // Optional on decode: rows cached before on-device titles came from
    // files without `ai_*` keys, and writing those keys changes the stamp.
    var titles: MeetingTitlesFields? = nil
    // Required schema marker: rows cached before `titles` carried the
    // summary's model miss once and reparse, so the "Summary by" line shows.
    var titlesModelSchemaVersion: Int = 1
    // Required schema marker: rows cached before Stats read the offset in
    // `recorded_at` miss once and reparse, so travel can't shift their day.
    var recordedAtSchemaVersion: Int = 1
    var recordedAt: CaptureRecordedAt? = nil
    var sourceApp: String? = nil
}

extension CachedRecentMeetingMetadata {
    /// Build a cache payload from a freshly parsed Home row.
    init(item: RecentMeetingItem) {
        self.title = item.title
        self.displayDate = item.date
        self.startDate = item.startDate
        self.endDate = item.endDate
        if case .needsReview(let count) = item.speakerStatus {
            self.speakerNeedsReviewCount = count
        } else {
            self.speakerNeedsReviewCount = nil
        }
        self.hasAudioHealth = item.audioHealth != nil
        self.audioHealthMicBoostOutcome = item.audioHealth?.micBoostPromptOutcome
        self.systemAudioSignalVerified = item.systemAudioSignalVerified
        self.speakerNames = item.speakerNames
        self.micVoices = item.micVoices
        self.transcriptionEngine = item.transcriptionEngine ?? ""
        self.importedAt = item.importedAt
        self.isStarred = item.isStarred
        self.captureID = item.captureID
        self.titles = item.titles
        self.recordedAt = item.recordedAt
        self.sourceApp = item.sourceApp
    }

    /// Rebuild a Home row from a cached payload. The audio attachment is resolved
    /// live by the caller so it stays correct across background recompression.
    func makeItem(transcriptURL: URL, audio: MeetingAudioAttachment?) -> RecentMeetingItem {
        RecentMeetingItem(
            title: title,
            date: displayDate,
            startDate: startDate,
            endDate: endDate,
            transcriptURL: transcriptURL,
            audio: audio,
            speakerStatus: speakerNeedsReviewCount.map { .needsReview($0) } ?? .ready,
            audioHealth: hasAudioHealth
                ? RecentMeetingAudioHealth(micBoostPromptOutcome: audioHealthMicBoostOutcome)
                : nil,
            systemAudioSignalVerified: systemAudioSignalVerified,
            speakerNames: speakerNames,
            micVoices: micVoices,
            transcriptionEngine: transcriptionEngine.isEmpty ? nil : transcriptionEngine,
            importedAt: importedAt,
            isStarred: isStarred ?? false,
            captureID: captureID,
            titles: titles ?? .empty,
            recordedAt: recordedAt,
            sourceApp: sourceApp
        )
    }
}

/// Thread-safe SQLite cache. Reads and writes are serialized through a lock so it
/// is safe to share the singleton across the background scan task and any future
/// concurrent caller.
final class RecentMeetingMetadataCache: @unchecked Sendable {
    private static let pruneInterval: TimeInterval = 60

    // Older app versions read only meeting_metadata. Keep bounded Today rows
    // outside that table so an old decoder cannot mistake them for full rows.
    private enum Table: String, CaseIterable {
        case full = "meeting_metadata"
        case today = "today_meeting_metadata"
    }

    /// App-wide cache, persisted under the app cache directory. Safe to delete;
    /// it is rebuilt lazily from disk on the next refresh.
    static let shared = RecentMeetingMetadataCache(
        databaseURL: MeetingStoragePaths.cacheFolder
            .appendingPathComponent("home_meeting_metadata.sqlite", isDirectory: false)
    )

    private let lock = NSLock()
    private var db: OpaquePointer?
    private var lookupStmtFull: OpaquePointer?
    private var lookupStmtToday: OpaquePointer?
    private var lastPruneAt: Date?
    private let decoder = JSONDecoder()

    /// - Parameter databaseURL: pass `nil` for a private in-memory cache (tests).
    init(databaseURL: URL?) {
        if let databaseURL {
            try? FileManager.default.createDirectory(
                at: databaseURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            // Owner-only: this is a derived cache of meeting metadata, keep it off
            // broader default permissions on multi-user systems.
            guard sqlite3_open(databaseURL.path, &db) == SQLITE_OK else {
                db = nil
                return
            }
            sqlite3_busy_timeout(db, 5_000)
            sqlite3_exec(db, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA temp_store=MEMORY;", nil, nil, nil)
            FileManager.default.restrictSQLiteArtifactsToOwnerOnly(at: databaseURL)
        } else {
            guard sqlite3_open(":memory:", &db) == SQLITE_OK else {
                db = nil
                return
            }
        }
        createTable()
    }

    deinit {
        if let lookupStmtFull { sqlite3_finalize(lookupStmtFull) }
        if let lookupStmtToday { sqlite3_finalize(lookupStmtToday) }
        if let db { sqlite3_close(db) }
    }

    private func createTable() {
        for table in Table.allCases {
            createTable(table)
        }
    }

    private func createTable(_ table: Table) {
        let sql = """
        CREATE TABLE IF NOT EXISTS \(table.rawValue) (
            path TEXT PRIMARY KEY,
            transcript_modified REAL NOT NULL,
            transcript_size INTEGER NOT NULL,
            summary_modified REAL NOT NULL,
            summary_size INTEGER NOT NULL,
            payload TEXT NOT NULL
        );
        """
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    /// Return the cached metadata for `path` only when the stored stamp matches
    /// the on-disk stamp exactly.
    func lookup(path: String, stamp: RecentMeetingCacheStamp) -> CachedRecentMeetingMetadata? {
        lookup(path: path, stamp: stamp, table: .full)
    }

    /// Today can use a complete row, but a bounded row never satisfies lookup().
    func lookupForToday(path: String, stamp: RecentMeetingCacheStamp) -> Row? {
        if let metadata = lookup(path: path, stamp: stamp, table: .full) {
            return Row(stamp: stamp, metadata: metadata)
        }
        return lookup(path: path, stamp: stamp, table: .today).map {
            Row(stamp: stamp, metadata: $0, includesSpeakerDetails: false)
        }
    }

    private func lookup(path: String, stamp: RecentMeetingCacheStamp, table: Table) -> CachedRecentMeetingMetadata? {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return nil }

        let stmt: OpaquePointer?
        switch table {
        case .full:
            if lookupStmtFull == nil {
                let sql = """
                SELECT payload FROM \(table.rawValue)
                WHERE path = ? AND transcript_modified = ? AND transcript_size = ?
                  AND summary_modified = 0 AND summary_size = -1;
                """
                _ = sqlite3_prepare_v2(db, sql, -1, &lookupStmtFull, nil)
            }
            stmt = lookupStmtFull
        case .today:
            if lookupStmtToday == nil {
                let sql = """
                SELECT payload FROM \(table.rawValue)
                WHERE path = ? AND transcript_modified = ? AND transcript_size = ?
                  AND summary_modified = 0 AND summary_size = -1;
                """
                _ = sqlite3_prepare_v2(db, sql, -1, &lookupStmtToday, nil)
            }
            stmt = lookupStmtToday
        }
        guard let stmt else { return nil }
        defer {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }

        sqlite3_bind_text(stmt, 1, path, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 2, stamp.transcriptModified)
        sqlite3_bind_int64(stmt, 3, stamp.transcriptSize)

        guard sqlite3_step(stmt) == SQLITE_ROW,
              let bytes = sqlite3_column_blob(stmt, 0) else { return nil }
        let byteCount = Int(sqlite3_column_bytes(stmt, 0))
        guard byteCount > 0 else { return nil }
        let data = Data(bytes: bytes, count: byteCount)
        guard let payload = try? decoder.decode(CachedRecentMeetingMetadata.self, from: data) else {
            return nil
        }
        return payload
    }

    /// A cached row plus the stamp it was stored under.
    struct Row: Sendable {
        let stamp: RecentMeetingCacheStamp
        let metadata: CachedRecentMeetingMetadata
        var includesSpeakerDetails: Bool = true
    }

    /// Every decodable cached row, keyed by path, in one query. The Home
    /// meetings search uses this to build its index without a prepared
    /// statement per meeting; callers still compare each row's stamp against
    /// the file on disk before trusting it. Rows that fail to decode (older
    /// payload shapes) are left out, which the caller treats as a miss.
    func allRows() -> [String: Row] {
        allRows(table: .full)
    }

    /// Full rows come first, but callers must match stamps before choosing one:
    /// a stale full row must not hide a newer bounded row at the same path.
    func allRowsForToday() -> [String: [Row]] {
        var rows = allRows().mapValues { [$0] }
        for (path, row) in allRows(table: .today) {
            rows[path, default: []].append(row)
        }
        return rows
    }

    private func allRows(table: Table) -> [String: Row] {
        // Copy the raw rows out under the lock, then decode after releasing
        // it, so Home's per-row lookups aren't stuck behind thousands of JSON
        // decodes.
        let rawRows = rawRowsForAllRows(table: table)
        let decoder = JSONDecoder()
        var rows: [String: Row] = [:]
        rows.reserveCapacity(rawRows.count)
        for raw in rawRows {
            guard let metadata = try? decoder.decode(CachedRecentMeetingMetadata.self, from: raw.data) else {
                continue
            }
            rows[raw.path] = Row(stamp: raw.stamp, metadata: metadata, includesSpeakerDetails: table == .full)
        }
        return rows
    }

    private func rawRowsForAllRows(table: Table) -> [(path: String, stamp: RecentMeetingCacheStamp, data: Data)] {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return [] }

        let sql = """
        SELECT path, transcript_modified, transcript_size, payload FROM \(table.rawValue)
        WHERE summary_modified = 0 AND summary_size = -1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        var rows: [(path: String, stamp: RecentMeetingCacheStamp, data: Data)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let pathCString = sqlite3_column_text(stmt, 0),
                  let payloadBytes = sqlite3_column_blob(stmt, 3) else { continue }
            let payloadLen = Int(sqlite3_column_bytes(stmt, 3))
            guard payloadLen > 0 else { continue }
            let stamp = RecentMeetingCacheStamp(
                transcriptModified: sqlite3_column_double(stmt, 1),
                transcriptSize: sqlite3_column_int64(stmt, 2)
            )
            rows.append((String(cString: pathCString), stamp, Data(bytes: payloadBytes, count: payloadLen)))
        }
        return rows
    }

    /// Insert or replace many rows in one transaction.
    func store(_ rows: [(path: String, stamp: RecentMeetingCacheStamp, metadata: CachedRecentMeetingMetadata)]) {
        store(rows, table: .full)
    }

    /// Bounded Today parses have their own namespace even on a shared cache.
    func storeToday(_ rows: [(path: String, stamp: RecentMeetingCacheStamp, metadata: CachedRecentMeetingMetadata)]) {
        store(rows, table: .today)
    }

    private func store(
        _ rows: [(path: String, stamp: RecentMeetingCacheStamp, metadata: CachedRecentMeetingMetadata)],
        table: Table
    ) {
        guard !rows.isEmpty else { return }
        let localEncoder = JSONEncoder()
        var encoded: [(path: String, stamp: RecentMeetingCacheStamp, data: Data)] = []
        encoded.reserveCapacity(rows.count)
        for row in rows {
            if let data = try? localEncoder.encode(row.metadata) {
                encoded.append((row.path, row.stamp, data))
            }
        }
        guard !encoded.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }

        let sql = """
        INSERT OR REPLACE INTO \(table.rawValue)
            (path, transcript_modified, transcript_size, summary_modified, summary_size, payload)
        VALUES (?, ?, ?, 0, -1, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }

        sqlite3_exec(db, "BEGIN;", nil, nil, nil)
        for row in encoded {
            sqlite3_bind_text(stmt, 1, row.path, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 2, row.stamp.transcriptModified)
            sqlite3_bind_int64(stmt, 3, row.stamp.transcriptSize)
            row.data.withUnsafeBytes { rawBuffer in
                let ptr = rawBuffer.bindMemory(to: CChar.self).baseAddress
                sqlite3_bind_text(stmt, 4, ptr, Int32(rawBuffer.count), SQLITE_TRANSIENT)
            }
            sqlite3_step(stmt)
            sqlite3_reset(stmt)
        }
        sqlite3_exec(db, "COMMIT;", nil, nil, nil)
    }

    /// Insert or replace the cached row for `path`.
    func store(path: String, stamp: RecentMeetingCacheStamp, metadata: CachedRecentMeetingMetadata) {
        store([(path, stamp, metadata)])
    }

    /// Drop cached rows whose transcript file no longer exists on disk, and report
    /// how many were removed. Stale rows accumulate whenever a meeting is deleted
    /// or moved (and, historically, when tests wrote fixture rows into the shared
    /// cache). A missing file is already a lookup miss, so these rows are harmless
    /// for correctness, but left unbounded they bloat the table — and if the whole
    /// cached set points at now-gone paths the Home view can strand at "No meetings
    /// yet". Pruning makes the cache self-healing.
    ///
    /// Kept cheap: one table scan to read the paths, a `stat` per row done outside
    /// the SQL step loop, then the missing rows deleted in a single transaction.
    /// Call it from the background refresh path only — never the main thread.
    @discardableResult
    func pruneMissingPaths(
        fileManager: FileManager = .default,
        inDirectory directory: URL? = nil,
        existingPaths: Set<String>? = nil
    ) -> Int {
        // The stats run outside the lock so a search or Today build that
        // needs the cache isn't held up for one `stat` per cached row.
        let paths = cachedPaths()
        guard !paths.isEmpty else { return 0 }

        let dirPrefix: String?
        if let directory, existingPaths != nil {
            let raw = directory.path
            dirPrefix = raw.hasSuffix("/") ? raw : raw + "/"
        } else {
            dirPrefix = nil
        }

        // A cancelled Home refresh stops statting here. Rows found missing so
        // far are still dropped; the rest wait for the next prune.
        var candidates: [String] = []
        for path in paths {
            if Task.isCancelled { break }
            if let dirPrefix, let existingPaths, path.hasPrefix(dirPrefix) {
                let relative = path.dropFirst(dirPrefix.count)
                if !relative.contains("/") {
                    if !existingPaths.contains(path) {
                        candidates.append(path)
                    }
                    continue
                }
            }
            if !fileManager.fileExists(atPath: path) {
                candidates.append(path)
            }
        }
        guard !candidates.isEmpty else { return 0 }

        lock.lock()
        defer { lock.unlock() }
        guard let db else { return 0 }
        // A file can come back between the stat above and taking the lock
        // (a meeting saved again at the same path), so check again here.
        let missing = candidates.filter { !fileManager.fileExists(atPath: $0) }
        guard !missing.isEmpty else { return 0 }

        sqlite3_exec(db, "BEGIN;", nil, nil, nil)
        for table in Table.allCases {
            var deleteStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM \(table.rawValue) WHERE path = ?;", -1, &deleteStmt, nil) == SQLITE_OK {
                for path in missing {
                    sqlite3_bind_text(deleteStmt, 1, path, -1, SQLITE_TRANSIENT)
                    sqlite3_step(deleteStmt)
                    sqlite3_reset(deleteStmt)
                }
            }
            sqlite3_finalize(deleteStmt)
        }
        sqlite3_exec(db, "COMMIT;", nil, nil, nil)
        return missing.count
    }

    private func cachedPaths() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return [] }

        var paths: [String] = []
        var selectStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT path FROM meeting_metadata UNION SELECT path FROM today_meeting_metadata;", -1, &selectStmt, nil) == SQLITE_OK {
            while sqlite3_step(selectStmt) == SQLITE_ROW {
                if let cString = sqlite3_column_text(selectStmt, 0) {
                    paths.append(String(cString: cString))
                }
            }
        }
        sqlite3_finalize(selectStmt)
        return paths
    }

    /// Run cache maintenance on the first refresh, then at most once per minute.
    /// The cache is never the source of truth for which meetings exist — the
    /// scanner enumerates the meetings folder — so pruning does not need to block
    /// every Home refresh to keep the derived index tidy.
    @discardableResult
    func pruneMissingPathsIfNeeded(
        now: Date = Date(),
        fileManager: FileManager = .default,
        inDirectory directory: URL? = nil,
        existingPaths: @autoclosure () -> Set<String>? = nil
    ) -> Int {
        lock.lock()
        if let lastPruneAt,
           now >= lastPruneAt,
           now.timeIntervalSince(lastPruneAt) < Self.pruneInterval {
            lock.unlock()
            return 0
        }
        lastPruneAt = now
        lock.unlock()

        let removed = pruneMissingPaths(
            fileManager: fileManager,
            inDirectory: directory,
            existingPaths: existingPaths()
        )
        if Task.isCancelled {
            // A cancelled prune stopped partway; let the next refresh finish it
            // instead of waiting out the interval.
            lock.lock()
            if lastPruneAt == now { lastPruneAt = nil }
            lock.unlock()
        }
        return removed
    }
}
