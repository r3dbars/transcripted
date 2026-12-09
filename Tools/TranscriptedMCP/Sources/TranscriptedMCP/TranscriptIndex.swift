import Foundation
import Darwin
import SQLite3
import TranscriptedCaptureKit

final class TranscriptIndex: @unchecked Sendable {
    /// `private(set)` rather than `private`, and `queue` internal, only so the
    /// cross-file writing extension (TranscriptIndex+Writing.swift) can run its
    /// statements on this connection under the same serial queue. Nothing
    /// outside this type should touch either.
    private(set) var db: OpaquePointer?
    let queue = DispatchQueue(label: "com.transcripted.mcp.index", qos: .utility)
    /// Internal, not `private`, only so the TranscriptIndex+*.swift extensions
    /// can reach it (`private` is file-scoped). Nothing outside this type should
    /// touch it.
    let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private let indexPath: URL
    private let reconcileLockPath: URL

    /// The meaning index (passages, vectors, ranking by meaning). Nil when no
    /// embedder was supplied; every search is then a word search. It keeps
    /// its own tables on its own connection to the same database file and
    /// does nothing until the first tool call.
    let meaning: MeaningSearch?

    /// `meetingTitle` gives a meeting's own title (from its file) for the
    /// meaning index's document prompt.
    init(
        indexDir: URL,
        embedder: (any PassageEmbedding)? = nil,
        meetingTitle: @escaping @Sendable (String) -> String? = { _ in nil },
        meaningSettings: MeaningSearch.Settings = MeaningSearch.Settings(),
        now: @escaping @Sendable () -> Date = { Date() },
        enabledKinds: @escaping @Sendable () -> Set<ContextKind> = { [.meeting, .dictation, .writing] }
    ) throws {
        self.indexPath = indexDir.appendingPathComponent("mcp_index.sqlite")
        self.reconcileLockPath = indexDir.appendingPathComponent("mcp_index.reconcile.lock", isDirectory: false)
        self.meaning = embedder.map {
            MeaningSearch(
                indexPath: indexDir.appendingPathComponent("mcp_index.sqlite"), embedder: $0,
                meetingTitle: meetingTitle, now: now, settings: meaningSettings,
                enabledKinds: enabledKinds
            )
        }
        let setupLockPath = indexDir.appendingPathComponent("mcp_index.setup.lock", isDirectory: false)
        try queue.sync {
            try Self.withExclusiveLock(at: setupLockPath) {
                try self.openAndSetup()
            }
        }
    }

    /// Lightweight read-only open for one-shot compare searches when the SQLite
    /// index already exists at the current schema version. Skips `setup.lock`,
    /// `PRAGMA quick_check`, and `CREATE TABLE` DDL. Returns `nil` when the index
    /// does not exist yet or needs schema setup/reconciliation first.
    init?(
        readOnlyIndexDir indexDir: URL,
        embedder: (any PassageEmbedding)? = nil,
        meetingTitle: @escaping @Sendable (String) -> String? = { _ in nil },
        now: @escaping @Sendable () -> Date = { Date() },
        meaningSettings: MeaningSearch.Settings = MeaningSearch.Settings(),
        enabledKinds: @escaping @Sendable () -> Set<ContextKind> = { [.meeting, .dictation, .writing] }
    ) {
        let dbURL = indexDir.appendingPathComponent("mcp_index.sqlite")
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return nil }
        self.indexPath = dbURL
        self.reconcileLockPath = indexDir.appendingPathComponent("mcp_index.reconcile.lock", isDirectory: false)
        self.meaning = embedder.map {
            MeaningSearch(
                indexPath: dbURL, embedder: $0,
                meetingTitle: meetingTitle, now: now, settings: meaningSettings,
                enabledKinds: enabledKinds
            )
        }
        let opened: Bool = queue.sync {
            var handle: OpaquePointer?
            guard sqlite3_open_v2(
                dbURL.path,
                &handle,
                SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX,
                nil
            ) == SQLITE_OK, let handle else {
                if let handle { sqlite3_close(handle) }
                return false
            }
            self.db = handle
            sqlite3_busy_timeout(handle, 5000)
            // Require the current schema version and at least the core tables
            // (so an empty DB created by an interrupted cold run falls back to
            // the normal setup + reconcile path).
            guard storedUserVersion() >= Self.schemaVersion else {
                sqlite3_close(handle)
                self.db = nil
                return false
            }
            return true
        }
        guard opened else { return nil }
    }

    deinit {
        queue.sync {
            if let db = db { sqlite3_close(db) }
        }
    }

    // MARK: - Setup

    /// Serializes a window across MCP client processes sharing one index. Setup
    /// uses it so two cold starts cannot remove the database underneath each
    /// other; reconcile uses a separate lock (see `reconcile`).
    private static func withExclusiveLock(
        at lockPath: URL,
        operation: () throws -> Void
    ) throws {
        let descriptor = open(lockPath.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw MCPIndexError.databaseOpenFailed("Could not open the index lock")
        }
        defer {
            _ = flock(descriptor, LOCK_UN)
            close(descriptor)
        }

        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else {
                throw MCPIndexError.databaseOpenFailed("Could not acquire the index lock")
            }
        }
        _ = chmod(lockPath.path, 0o600)
        try operation()
    }

    private func openAndSetup() throws {
        if sqlite3_open(indexPath.path, &db) != SQLITE_OK {
            throw MCPIndexError.databaseOpenFailed(dbError())
        }
        configureDatabase()

        if let result = quickCheck(), result != "ok" {
            log("Index corrupt, rebuilding")
            try recoverCorruptIndex()
        }

        try applySchemaVersionGate()
        createTables()
        // Only ever raise it. An older helper still running from before an
        // update must not roll the version back, or the next newer helper to
        // open would rebuild again.
        if storedUserVersion() < Self.schemaVersion {
            exec("PRAGMA user_version=\(Self.schemaVersion)")
        }
    }

    /// Bump when the derived index shape changes so existing on-disk indexes are
    /// rebuilt from disk on next open. v2 added `meeting_summary_items`; v3 added
    /// the meeting-summary FTS document used by general search; v4 adds action
    /// item `status` and `due` metadata; v5 makes that metadata searchable; v6
    /// adds the writing day tables and stops indexing `Writing_` files found in
    /// a shared folder as meetings. v7 re-reads YAML-escaped titles and speaker
    /// metadata using the app-compatible scalar decoder; v8 reindexes legacy day
    /// entries with stable IDs instead of old per-parse random IDs; v9 reclassifies
    /// metadata-identified dictation days that older indexes treated as meetings;
    /// v10 reparses dictation bodies whose Markdown headings became false entries.
    /// `meeting_summary_items` stays in the v10 DDL and continues to be populated
    /// on meeting index writes so still-running older v10 helpers never see
    /// stale or empty summary items. The meaning index has its own version
    /// (`MeaningStore.schemaVersion`), so it can rebuild without this one.
    private static let schemaVersion: Int32 = 10

    /// An already-indexed meeting whose transcript mtime is unchanged is skipped
    /// by `reconcile`, so a schema addition (new table/column) would never
    /// populate for it. When the stored `user_version` is older than the current
    /// schema, empty the index so the next reconcile rebuilds every derived
    /// table from disk. (Old/unversioned indexes report 0, indistinguishable
    /// from a fresh DB — emptying an empty fresh DB is a harmless no-op.)
    ///
    /// It drops the tables in place, in one transaction, rather than deleting
    /// the file: every agent runs its own server on this index, and after an
    /// update some are still the old version. Deleting the database under
    /// their open connections left them failing every query with "disk I/O
    /// error" until they were restarted.
    private func applySchemaVersionGate() throws {
        guard storedUserVersion() < Self.schemaVersion else { return }
        log("Index schema older than v\(Self.schemaVersion), rebuilding from disk")
        try dropAllTables()
    }

    /// Empties a corrupt index so the next reconcile rebuilds it from disk.
    /// Like the schema gate it first tries in place, so other servers' open
    /// connections keep working. Only when that leaves the file still corrupt
    /// is the database deleted, together with its `-wal` and `-shm` files: a
    /// stale WAL left beside a new file could be replayed into it. The caller
    /// holds the setup lock, so no other server is setting up meanwhile.
    private func recoverCorruptIndex() throws {
        if (try? dropAllTables()) != nil, quickCheck() == "ok" {
            return
        }
        sqlite3_close(db)
        db = nil
        for suffix in ["", "-wal", "-shm", "-journal"] {
            let url = URL(fileURLWithPath: indexPath.path + suffix)
            try? FileManager.default.removeItem(at: url)
        }
        if sqlite3_open(indexPath.path, &db) != SQLITE_OK {
            throw MCPIndexError.databaseOpenFailed(dbError())
        }
        configureDatabase()
    }

    private func storedUserVersion() -> Int32 {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int(stmt, 0) : 0
    }

    /// Apply owner-only file permissions and WAL pragmas to an already-opened database handle.
    /// Mirrors SpeakerDatabase.configureOpenDatabase() — called on initial open and after
    /// corruption-recovery re-open so setup logic stays in one place.
    private func configureDatabase() {
        chmod(indexPath.path, 0o600)
        exec("PRAGMA journal_mode=WAL")
        exec("PRAGMA busy_timeout=5000")
        exec("PRAGMA synchronous=NORMAL")
        exec("PRAGMA cache_size=-4096")
    }

    /// Ask SQLite to free clean page-cache pages back to the allocator.
    func releaseMemory() {
        queue.sync {
            if let db { _ = sqlite3_db_release_memory(db) }
        }
    }

    // MARK: - Reconciliation

    func reconcile(
        meetingsDir: URL,
        dictationsDir: URL,
        updateEmbeddings: Bool = true
    ) throws {
        try reconcile(
            meetingDirs: [meetingsDir],
            dictationDirs: [dictationsDir],
            updateEmbeddings: updateEmbeddings
        )
    }

    func reconcile(
        meetingDirs: [URL],
        dictationDirs: [URL],
        writingDirs: [URL] = [],
        updateEmbeddings: Bool = true
    ) throws {
        // Every MCP client (a desktop chat app, an IDE agent, ...) launches its own
        // server against the same index. Without this lock two processes reconcile
        // the same files at once: both see a file as new, both insert it, and the
        // loser fails with "UNIQUE constraint failed: meeting_summary_documents.filename",
        // which used to abort its whole pass. Holding the lock, the second process
        // re-reads the indexed mtimes after the first commits and skips that work.
        // The lock is taken before `queue`, not inside it: waiting on another
        // process's pass must not block this server's own read tools, which share
        // `queue` and can read the WAL database while the other process writes.
        var failedFileCount = 0
        var firstFailure: Error?
        try Self.withExclusiveLock(at: reconcileLockPath) {
            try queue.sync {
                var seenPaths: Set<String> = []
                var unreadablePaths: Set<String> = []
                var diskMap: [String: ContextArtifactFile] = [:]

                // A file's kind comes from the file (prefix / capture_type), not
                // from which directory list found it, so the flat shared-folder
                // fallback (all three lists are the same folder) stays correct.
                for directory in meetingDirs + dictationDirs + writingDirs {
                    let directoryPath = directory.standardizedFileURL.path
                    guard !seenPaths.contains(directoryPath) else { continue }
                    seenPaths.insert(directoryPath)

                    guard let files = TranscriptLoader.enumerateArtifactsIfReadable(in: directory) else {
                        unreadablePaths.insert(directoryPath)
                        continue
                    }
                    for file in files {
                        let filename = file.url.deletingPathExtension().lastPathComponent
                        if diskMap[filename] == nil {
                            diskMap[filename] = file
                        }
                    }
                }

                let indexed = try getIndexedModDates()
                let orphans = try orphanedFilenames()

                struct PendingReconcileItem {
                    let filename: String
                    let info: ContextArtifactFile
                    let isUpdate: Bool
                    let needsDelete: Bool
                }

                var pendingIndex: [PendingReconcileItem] = []
                for (filename, info) in diskMap {
                    if let indexedMod = indexed[filename] {
                        if abs(info.modDate - indexedMod) > 0.001 {
                            pendingIndex.append(PendingReconcileItem(
                                filename: filename, info: info, isUpdate: true, needsDelete: true
                            ))
                        }
                    } else {
                        pendingIndex.append(PendingReconcileItem(
                            filename: filename, info: info, isUpdate: false, needsDelete: orphans.contains(filename)
                        ))
                    }
                }

                // Index new or updated files in chunked transactions (avoiding
                // per-file SAVEPOINT subjournal overhead on the happy path; on
                // any error the chunk rolls back and replays per-file for exact
                // fault isolation).
                let chunkSize = Self.reconcileBatchSize
                var offset = 0
                while offset < pendingIndex.count {
                    let end = min(offset + chunkSize, pendingIndex.count)
                    let chunk = pendingIndex[offset..<end]
                    offset = end
                    do {
                        try execOrThrow("BEGIN EXCLUSIVE")
                        var committed = false
                        defer { if !committed { exec("ROLLBACK") } }
                        for item in chunk {
                            try autoreleasepool {
                                let modDate = item.isUpdate
                                    ? ((try? item.info.url.resourceValues(forKeys: [.contentModificationDateKey])
                                        .contentModificationDate?.timeIntervalSince1970) ?? item.info.modDate)
                                    : item.info.modDate
                                let wrote = try indexOneLocked(
                                    file: item.info.url,
                                    filename: item.filename,
                                    modDate: modDate,
                                    kind: item.info.kind,
                                    clearExisting: item.needsDelete
                                )
                                if item.isUpdate && !wrote {
                                    try deleteIndexedRows(filename: item.filename)
                                }
                            }
                        }
                        try execOrThrow("COMMIT")
                        committed = true
                    } catch {
                        // Replay this chunk one file at a time so one failing
                        // file never drops the other files in its batch.
                        for item in chunk {
                            do {
                                try execOrThrow("BEGIN EXCLUSIVE")
                                var committed = false
                                defer { if !committed { exec("ROLLBACK") } }
                                let modDate = item.isUpdate
                                    ? ((try? item.info.url.resourceValues(forKeys: [.contentModificationDateKey])
                                        .contentModificationDate?.timeIntervalSince1970) ?? item.info.modDate)
                                    : item.info.modDate
                                let wrote = try indexOneLocked(
                                    file: item.info.url,
                                    filename: item.filename,
                                    modDate: modDate,
                                    kind: item.info.kind,
                                    clearExisting: item.needsDelete
                                )
                                if item.isUpdate && !wrote {
                                    try deleteIndexedRows(filename: item.filename)
                                }
                                try execOrThrow("COMMIT")
                                committed = true
                            } catch {
                                failedFileCount += 1
                                if firstFailure == nil { firstFailure = error }
                            }
                        }
                    }
                }

                // Remove stale entries in chunked transactions (with per-file
                // fallback on error). A folder that can't be opened (an ejected
                // drive, a lost permission) is not an empty one: its kind's rows
                // stay until it can be read again, so it doesn't wipe the index
                // and every embedding only to rebuild them all later.
                let keptFilenames = try filenamesOfUnreadableKinds(
                    unreadablePaths: unreadablePaths,
                    meetingDirs: meetingDirs,
                    dictationDirs: dictationDirs,
                    writingDirs: writingDirs
                )
                if !keptFilenames.isEmpty {
                    log("Reconcile kept indexed rows for a capture folder it couldn't open")
                }
                let staleFilenames = indexed.keys.filter { diskMap[$0] == nil && !keptFilenames.contains($0) }
                var staleOffset = 0
                while staleOffset < staleFilenames.count {
                    let end = min(staleOffset + chunkSize, staleFilenames.count)
                    let chunk = staleFilenames[staleOffset..<end]
                    staleOffset = end
                    do {
                        try execOrThrow("BEGIN EXCLUSIVE")
                        var committed = false
                        defer { if !committed { exec("ROLLBACK") } }
                        for filename in chunk {
                            try deleteIndexedRows(filename: filename)
                        }
                        try execOrThrow("COMMIT")
                        committed = true
                    } catch {
                        for filename in chunk {
                            do {
                                try execOrThrow("BEGIN EXCLUSIVE")
                                var committed = false
                                defer { if !committed { exec("ROLLBACK") } }
                                try deleteIndexedRows(filename: filename)
                                try execOrThrow("COMMIT")
                                committed = true
                            } catch {
                                failedFileCount += 1
                                if firstFailure == nil { firstFailure = error }
                            }
                        }
                    }
                }
                if let db {
                    _ = sqlite3_db_release_memory(db)
                }
            }
        }

        // Tell the meaning index the library changed; it catches up in the
        // background (once a tool call has started it) and never fails the
        // reconcile. Runs even when some files failed, so the files that did
        // index still get passages.
        if updateEmbeddings {
            meaning?.noteLibraryChanged()
        }

        if let firstFailure {
            log("Reconcile skipped files that failed to index (count_bucket=\(MCPLogPrivacy.countBucket(failedFileCount)))")
            throw MCPReconcileFileFailures(failedFileCount: failedFileCount, firstFailure: firstFailure)
        }
    }

    private func getIndexedModDates() throws -> [String: TimeInterval] {
        var result: [String: TimeInterval] = [:]
        var stmt: OpaquePointer?
        let sql = """
            SELECT filename, json_modified_at FROM meetings
            UNION ALL
            SELECT filename, json_modified_at FROM dictation_days
            UNION ALL
            SELECT filename, json_modified_at FROM writing_days
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MCPIndexError.queryFailed(dbError())
        }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            let filename = String(cString: sqlite3_column_text(stmt, 0))
            let modDate = sqlite3_column_double(stmt, 1)
            result[filename] = modDate
        }
        return result
    }

    private static let reconcileBatchSize = 50

    /// Indexed filenames of every kind with a folder that couldn't be opened
    /// this pass. Must run on `queue`.
    private func filenamesOfUnreadableKinds(
        unreadablePaths: Set<String>,
        meetingDirs: [URL],
        dictationDirs: [URL],
        writingDirs: [URL]
    ) throws -> Set<String> {
        guard !unreadablePaths.isEmpty else { return [] }
        func unreadable(_ dirs: [URL]) -> Bool {
            dirs.contains { unreadablePaths.contains($0.standardizedFileURL.path) }
        }
        var tables: [String] = []
        if unreadable(meetingDirs) { tables.append("meetings") }
        if unreadable(dictationDirs) { tables.append("dictation_days") }
        if unreadable(writingDirs) { tables.append("writing_days") }
        var result: Set<String> = []
        for table in tables {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT filename FROM \(table)", -1, &stmt, nil) == SQLITE_OK else {
                throw MCPIndexError.queryFailed(dbError())
            }
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                result.insert(colText(stmt, 0))
            }
        }
        return result
    }

    /// Filenames that still have leftover derived rows without a parent row
    /// (for example from an earlier interrupted pass), so brand-new files can
    /// normally skip `deleteIndexedRows` while leftover rows still heal.
    private func orphanedFilenames() throws -> Set<String> {
        var result: Set<String> = []
        var stmt: OpaquePointer?
        let sql = """
            SELECT filename FROM meeting_summary_documents WHERE filename NOT IN (SELECT filename FROM meetings)
            UNION
            SELECT filename FROM meeting_summary_items WHERE filename NOT IN (SELECT filename FROM meetings)
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MCPIndexError.queryFailed(dbError())
        }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            result.insert(String(cString: sqlite3_column_text(stmt, 0)))
        }
        return result
    }

    /// Returns false when the file couldn't be parsed, so nothing was written.
    /// Must run inside an active write transaction / savepoint.
    @discardableResult
    private func indexOneLocked(
        file url: URL,
        filename: String,
        modDate: TimeInterval,
        kind: ContextArtifactKind,
        clearExisting: Bool
    ) throws -> Bool {
        switch kind {
        case .meeting:
            return try indexMeetingLocked(file: url, filename: filename, modDate: modDate, clearExisting: clearExisting)
        case .dictationDay:
            return try indexDictationDayLocked(file: url, filename: filename, modDate: modDate, clearExisting: clearExisting)
        case .writingDay:
            return try indexWritingDayLocked(file: url, filename: filename, modDate: modDate, clearExisting: clearExisting)
        }
    }

    private func indexMeetingLocked(
        file url: URL,
        filename: String,
        modDate: TimeInterval,
        clearExisting: Bool
    ) throws -> Bool {
        guard let loaded = TranscriptLoader.loadMeetingWithSummary(url) else { return false }
        let transcript = loaded.transcript
        let speakers = TranscriptLoader.speakerLookup(from: transcript)

        let dateOnly = String(transcript.recording.date.prefix(10))
        let wordCount = transcript.speakers.reduce(0) { $0 + $1.wordCount }

        if clearExisting {
            try deleteIndexedRows(filename: filename)
        }

        try bindExec(
            "INSERT OR REPLACE INTO meetings (filename, date, datetime, duration_seconds, speaker_count, word_count, json_modified_at) VALUES (?,?,?,?,?,?,?)",
            bindings: [
                .text(filename), .text(dateOnly), .text(transcript.recording.date),
                .int(transcript.recording.durationSeconds), .int(transcript.speakers.count),
                .int(wordCount), .double(modDate)
            ]
        )

        try bindExecRows(
            "INSERT OR REPLACE INTO meeting_speakers (filename, speaker_name, persistent_speaker_id, word_count, speaking_seconds) VALUES (?,?,?,?,?)",
            rows: transcript.speakers.map { speaker -> [SQLBinding] in
                [
                    .text(filename), .text(speaker.name),
                    speaker.persistentSpeakerId.map { .text($0) } ?? .null,
                    .int(speaker.wordCount), .double(speaker.speakingSeconds)
                ]
            }
        )

        try bindExecRows(
            "INSERT INTO utterances (filename, speaker_name, utterance_start, utterance_end, text) VALUES (?,?,?,?,?)",
            rows: transcript.utterances.map { utterance -> [SQLBinding] in
                let speakerName = speakers[utterance.speakerId]?.name ?? "Unknown"
                return [
                    .text(filename), .text(speakerName),
                    .double(utterance.start), .double(utterance.end), .text(utterance.text)
                ]
            }
        )

        if let summary = loaded.summary {
            try insertSummaryItems(summary, filename: filename)
            try insertSummarySearchDocument(summary, filename: filename)
        }

        log("Indexed meeting (utterance_count_bucket=\(MCPLogPrivacy.countBucket(transcript.utterances.count)))")
        return true
    }

    private enum SummaryItemKind {
        static let decision = "decision"
        static let actionItem = "action_item"
        static let openQuestion = "open_question"
    }

    /// Keep populating `meeting_summary_items` while sharing schema v10 so any
    /// still-running older v10 MCP helper sees current rows after a reindex.
    private func insertSummaryItems(_ summary: ParsedMeetingSummary, filename: String) throws {
        try bindExecRows(
            "INSERT INTO meeting_summary_items (filename, kind, position, owner, text) VALUES (?,?,?,?,?)",
            rows: summary.decisions.enumerated().map { position, text -> [SQLBinding] in
                [.text(filename), .text(SummaryItemKind.decision), .int(position), .null, .text(text)]
            }
        )
        try bindExecRows(
            "INSERT INTO meeting_summary_items (filename, kind, position, owner, text, status, due) VALUES (?,?,?,?,?,?,?)",
            rows: summary.actionItems.enumerated().map { position, item -> [SQLBinding] in
                [
                    .text(filename), .text(SummaryItemKind.actionItem), .int(position),
                    item.owner.map { .text($0) } ?? .null, .text(item.text),
                    item.status.map { .text($0) } ?? .null,
                    item.due.map { .text($0) } ?? .null
                ]
            }
        )
        try bindExecRows(
            "INSERT INTO meeting_summary_items (filename, kind, position, owner, text) VALUES (?,?,?,?,?)",
            rows: summary.openQuestions.enumerated().map { position, text -> [SQLBinding] in
                [.text(filename), .text(SummaryItemKind.openQuestion), .int(position), .null, .text(text)]
            }
        )
    }

    /// The prose summary shares the `title` column (title on the first
    /// line, summary after it) so v10 indexes need no rebuild, which would
    /// also drop every embedding. Search splits them again for display.
    private func insertSummarySearchDocument(_ summary: ParsedMeetingSummary, filename: String) throws {
        let titleAndSummary = [summary.title ?? "", summary.summary ?? ""]
            .map { $0.split(whereSeparator: \.isNewline).joined(separator: " ") }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try bindExec(
            """
            INSERT INTO meeting_summary_documents
                (filename, title, attendees, decisions, action_items, open_questions)
            VALUES (?,?,?,?,?,?)
            """,
            bindings: [
                .text(filename),
                .text(summary.summary == nil ? (summary.title ?? "") : titleAndSummary),
                .text(summary.attendees.joined(separator: "\n")),
                .text(summary.decisions.joined(separator: "\n")),
                .text(summary.actionItems.map(\.text).joined(separator: "\n")),
                .text(summary.openQuestions.joined(separator: "\n"))
            ]
        )
    }

    private func indexDictationDayLocked(
        file url: URL,
        filename: String,
        modDate: TimeInterval,
        clearExisting: Bool
    ) throws -> Bool {
        guard let day = TranscriptLoader.loadDictationDay(url) else { return false }

        let latestEntryDate = day.entries.last?.createdAt ?? "\(day.date)T00:00:00+0000"

        if clearExisting {
            try deleteIndexedRows(filename: filename)
        }

        try bindExec(
            "INSERT OR REPLACE INTO dictation_days (filename, date, datetime, markdown_filename, entry_count, word_count, json_modified_at) VALUES (?,?,?,?,?,?,?)",
            bindings: [
                .text(filename),
                .text(day.date),
                .text(latestEntryDate),
                .text(day.markdownFilename),
                .int(day.entryCount),
                .int(day.wordCount),
                .double(modDate)
            ]
        )

        try bindExecRows(
            "INSERT INTO dictation_entries (filename, entry_id, title, created_at, source_app_name, source_app_bundle_id, delivery, word_count, character_count, text) VALUES (?,?,?,?,?,?,?,?,?,?)",
            rows: day.entries.map { entry -> [SQLBinding] in
                [
                    .text(filename),
                    .text(entry.id),
                    .text(entry.title),
                    .text(entry.createdAt),
                    .text(entry.sourceAppName),
                    entry.sourceAppBundleId.map { .text($0) } ?? .null,
                    .text(entry.delivery),
                    .int(entry.wordCount),
                    .int(entry.characterCount),
                    .text(entry.text)
                ]
            }
        )

        log("Indexed dictation day (entry_count_bucket=\(MCPLogPrivacy.countBucket(day.entries.count)))")
        return true
    }

    /// Deletes every derived row for one file. Must run inside a transaction.
    /// Internal (not `private`) so TranscriptIndex+Writing.swift's indexer
    /// clears rows the same way the meeting and dictation indexers do.
    func deleteIndexedRows(filename: String) throws {
        try bindExec("DELETE FROM utterances WHERE filename = ?", bindings: [.text(filename)])
        try bindExec("DELETE FROM meeting_summary_items WHERE filename = ?", bindings: [.text(filename)])
        try bindExec("DELETE FROM meeting_summary_documents WHERE filename = ?", bindings: [.text(filename)])
        try bindExec("DELETE FROM meeting_speakers WHERE filename = ?", bindings: [.text(filename)])
        try bindExec("DELETE FROM meetings WHERE filename = ?", bindings: [.text(filename)])
        try bindExec("DELETE FROM dictation_entries WHERE filename = ?", bindings: [.text(filename)])
        try bindExec("DELETE FROM dictation_days WHERE filename = ?", bindings: [.text(filename)])
        try bindExec("DELETE FROM writing_entries WHERE filename = ?", bindings: [.text(filename)])
        try bindExec("DELETE FROM writing_days WHERE filename = ?", bindings: [.text(filename)])
    }

    // MARK: - SQLite Helpers
    //
    // Thin wrappers over the shared free functions in SQLiteHelpers.swift,
    // bound to this instance's `db` handle. Kept as instance methods so every
    // existing call site in this file (bind(...), bindExec(...), etc.) is
    // unchanged.

    /// Internal, not `private`, only so the TranscriptIndex+*.swift extensions
    /// can reach it (`private` is file-scoped). Nothing outside this type should
    /// touch it.
    func bind(stmt: OpaquePointer?, index: Int32, value: SQLBinding) {
        sqlBind(stmt: stmt, index: index, value: value)
    }

    private func bindExec(_ sql: String, bindings: [SQLBinding]) throws {
        try sqlBindExec(db: db, sql: sql, bindings: bindings)
    }

    private func bindExecRows(_ sql: String, rows: [[SQLBinding]]) throws {
        try sqlBindExecRows(db: db, sql: sql, rows: rows)
    }

    /// Not `private` — TranscriptIndex+Schema.swift's createTables() extension
    /// calls this cross-file, and `private` is file-scoped in Swift.
    func exec(_ sql: String) {
        sqlExec(db: db, sql: sql)
    }

    private func execOrThrow(_ sql: String) throws {
        try sqlExecOrThrow(db: db, sql: sql)
    }

    /// Internal, not `private`, only so the TranscriptIndex+*.swift extensions
    /// can reach it (`private` is file-scoped). Nothing outside this type should
    /// touch it.
    func colText(_ stmt: OpaquePointer?, _ col: Int32) -> String {
        sqlColText(stmt, col)
    }

    /// Internal, not `private`, only so the TranscriptIndex+*.swift extensions
    /// can reach it (`private` is file-scoped). Nothing outside this type should
    /// touch it.
    func colTextOptional(_ stmt: OpaquePointer?, _ col: Int32) -> String? {
        sqlColTextOptional(stmt, col)
    }

    /// Internal, not `private`, only so the TranscriptIndex+*.swift extensions
    /// can reach it (`private` is file-scoped). Nothing outside this type should
    /// touch it.
    func dbError() -> String {
        sqlDBError(db)
    }
}

/// Keeps the stdio attach path bounded by making the word index available
/// first. The meaning index starts later, on the first tool call.
enum MCPStartupIndexing {
    static func prepareForAttach(
        index: TranscriptIndex,
        meetingDirs: [URL],
        dictationDirs: [URL],
        writingDirs: [URL] = []
    ) throws {
        do {
            try index.reconcile(
                meetingDirs: meetingDirs,
                dictationDirs: dictationDirs,
                writingDirs: writingDirs,
                updateEmbeddings: false
            )
        } catch is MCPReconcileFileFailures {
            // Some files failed but the rest are indexed and the index is usable.
            // reconcile already logged the count; the watcher retries on change.
            // Pre-pass errors (lock, database) still stop startup.
        }
    }
}
