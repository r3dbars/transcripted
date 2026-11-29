import Foundation
import SQLite3

/// The meaning index on disk: passages cut from the word index's rows, their
/// vectors, and a full-text table over the passages for the word-share bonus.
///
/// It has its own connection to the same `mcp_index.sqlite` the word index
/// uses and only writes its own `meaning_*` tables. The word index never
/// waits on it: passages are rebuilt per file in short transactions, and
/// nothing here touches the word tables. Vectors are keyed by passage content
/// and embedder identity, so a reindexed file whose text did not change keeps
/// its vectors, and a different model or prompt version re-embeds.
///
/// Only the process holding the embed lock writes (see `MeaningSearch`).
/// Readers tolerate missing tables: before the first pass there is nothing to
/// read and every read returns empty.
final class MeaningStore: @unchecked Sendable {
    /// Bump to drop and rebuild every meaning table (the word index is never
    /// touched).
    static let schemaVersion = 1

    private let dbPath: URL
    private var db: OpaquePointer?
    private var openFailed = false
    private let queue = DispatchQueue(label: "com.transcripted.mcp.meaning", qos: .utility)

    init(dbPath: URL) {
        self.dbPath = dbPath
    }

    deinit {
        queue.sync {
            if let db { sqlite3_close(db) }
        }
    }

    /// Opens the connection on first use, so a helper that is never asked
    /// anything never opens it. Must run on `queue`.
    private func connection() -> OpaquePointer? {
        if let db { return db }
        guard !openFailed else { return nil }
        var handle: OpaquePointer?
        guard sqlite3_open_v2(dbPath.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            openFailed = true
            log("Meaning index could not open the database")
            return nil
        }
        sqlite3_exec(handle, "PRAGMA busy_timeout=5000", nil, nil, nil)
        sqlite3_exec(handle, "PRAGMA journal_mode=WAL", nil, nil, nil)
        sqlite3_exec(handle, "PRAGMA synchronous=NORMAL", nil, nil, nil)
        db = handle
        return handle
    }

    // MARK: - Schema (writer only)

    /// Drops the old sentence-vector tables, rebuilds the meaning tables when
    /// their schema version changed, and empties the passage list when the
    /// passage rules changed (passages are rebuilt; unchanged text keeps its
    /// vector only when the rules version that names it is unchanged).
    func prepareSchema() throws {
        try queue.sync {
            guard let db = connection() else { throw MCPIndexError.databaseOpenFailed("meaning index") }
            for legacy in ["utterance_vectors", "dictation_entry_vectors", "embedding_cache", "embedding_meta"] {
                try sqlExecOrThrow(db: db, sql: "DROP TABLE IF EXISTS \(legacy)")
            }
            let stored = metaValueLocked("schema").flatMap(Int.init)
            if stored != Self.schemaVersion {
                try sqlExecOrThrow(db: db, sql: "BEGIN IMMEDIATE")
                do {
                    for table in ["meaning_passages_fts", "meaning_passages", "meaning_vectors", "meaning_files", "meaning_meta"] {
                        try sqlExecOrThrow(db: db, sql: "DROP TABLE IF EXISTS \(table)")
                    }
                    try createTablesLocked(db)
                    try setMetaLocked("schema", String(Self.schemaVersion))
                    try sqlExecOrThrow(db: db, sql: "COMMIT")
                } catch {
                    sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                    throw error
                }
            } else {
                try createTablesLocked(db)
            }
            if metaValueLocked("rules").flatMap(Int.init) != MeaningPassageRules.version {
                try sqlExecOrThrow(db: db, sql: "BEGIN IMMEDIATE")
                do {
                    try sqlExecOrThrow(db: db, sql: "DELETE FROM meaning_files")
                    // Not synced until every file is cut again.
                    try sqlExecOrThrow(db: db, sql: "DELETE FROM meaning_meta WHERE key = 'synced_at'")
                    try setMetaLocked("rules", String(MeaningPassageRules.version))
                    try bumpGenerationLocked()
                    try sqlExecOrThrow(db: db, sql: "COMMIT")
                } catch {
                    sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                    throw error
                }
            }
        }
    }

    private func createTablesLocked(_ db: OpaquePointer) throws {
        let statements = [
            "CREATE TABLE IF NOT EXISTS meaning_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)",
            "CREATE TABLE IF NOT EXISTS meaning_files (filename TEXT PRIMARY KEY, source_modified REAL NOT NULL)",
            """
            CREATE TABLE IF NOT EXISTS meaning_passages (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                filename TEXT NOT NULL,
                kind TEXT NOT NULL,
                entry_id TEXT,
                ordinal INTEGER NOT NULL,
                date TEXT NOT NULL,
                datetime TEXT NOT NULL,
                title TEXT,
                text TEXT NOT NULL,
                turns TEXT,
                is_summary INTEGER NOT NULL DEFAULT 0,
                label TEXT,
                app TEXT,
                delivery TEXT,
                hash BLOB NOT NULL
            )
            """,
            "CREATE INDEX IF NOT EXISTS idx_meaning_passages_filename ON meaning_passages(filename)",
            "CREATE INDEX IF NOT EXISTS idx_meaning_passages_hash ON meaning_passages(hash)",
            """
            CREATE VIRTUAL TABLE IF NOT EXISTS meaning_passages_fts USING fts5(
                text, content='meaning_passages', content_rowid='id', tokenize='porter unicode61'
            )
            """,
            """
            CREATE TRIGGER IF NOT EXISTS meaning_passages_ai AFTER INSERT ON meaning_passages BEGIN
                INSERT INTO meaning_passages_fts(rowid, text) VALUES (new.id, new.text);
            END
            """,
            """
            CREATE TRIGGER IF NOT EXISTS meaning_passages_ad AFTER DELETE ON meaning_passages BEGIN
                INSERT INTO meaning_passages_fts(meaning_passages_fts, rowid, text) VALUES ('delete', old.id, old.text);
            END
            """,
            """
            CREATE TABLE IF NOT EXISTS meaning_vectors (
                hash BLOB NOT NULL,
                identity TEXT NOT NULL,
                vec BLOB NOT NULL,
                written_at INTEGER NOT NULL,
                PRIMARY KEY (hash, identity)
            ) WITHOUT ROWID
            """,
        ]
        for sql in statements { try sqlExecOrThrow(db: db, sql: sql) }
    }

    // MARK: - Passages (writer only)

    struct FileStamp: Equatable {
        let kind: ContextKind
        let modified: Double
    }

    /// Every capture file in the word index, with its kind and stamp.
    func lexicalFiles() throws -> [String: FileStamp] {
        try queue.sync {
            var files: [String: FileStamp] = [:]
            let sql = """
                SELECT filename, 'meeting', json_modified_at FROM meetings
                UNION ALL SELECT filename, 'dictation', json_modified_at FROM dictation_days
                UNION ALL SELECT filename, 'writing', json_modified_at FROM writing_days
                """
            try rowsLocked(sql, []) { stmt in
                let kind = ContextKind(rawValue: sqlColText(stmt, 1)) ?? .meeting
                files[sqlColText(stmt, 0)] = FileStamp(kind: kind, modified: sqlite3_column_double(stmt, 2))
            }
            return files
        }
    }

    /// The stamp each file's passages were built from.
    func builtFiles() throws -> [String: Double] {
        try queue.sync {
            var files: [String: Double] = [:]
            try rowsLocked("SELECT filename, source_modified FROM meaning_files", []) { stmt in
                files[sqlColText(stmt, 0)] = sqlite3_column_double(stmt, 1)
            }
            return files
        }
    }

    /// Rebuilds one file's passages from the word index in one transaction,
    /// so the rows read and the stamp recorded always match. A file that left
    /// the word index loses its passages. `meetingTitle` is the file's own
    /// title (read by the caller before the transaction), if any.
    func rebuildPassages(filename: String, kind: ContextKind, meetingTitle: String?) throws {
        try queue.sync {
            guard let db = connection() else { throw MCPIndexError.databaseOpenFailed("meaning index") }
            try sqlExecOrThrow(db: db, sql: "BEGIN IMMEDIATE")
            do {
                let built = try readPassagesLocked(filename: filename, kind: kind, meetingTitle: meetingTitle)
                try sqlBindExec(db: db, sql: "DELETE FROM meaning_passages WHERE filename = ?", bindings: [.text(filename)])
                if let built {
                    try sqlBindExecRows(
                        db: db,
                        sql: """
                            INSERT INTO meaning_passages
                                (filename, kind, entry_id, ordinal, date, datetime, title, text, turns, is_summary, label, app, delivery, hash)
                            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                            """,
                        rows: built.passages.map { p in
                            [
                                .text(p.filename), .text(p.kind.rawValue), p.entryId.map { .text($0) } ?? .null,
                                .int(p.ordinal), .text(p.date), .text(p.datetime), p.title.map { .text($0) } ?? .null,
                                .text(p.text), p.turns.isEmpty ? .null : .text(Self.encode(p.turns)),
                                .int(p.isSummary ? 1 : 0), p.label.map { .text($0) } ?? .null, p.sourceAppName.map { .text($0) } ?? .null,
                                p.delivery.map { .text($0) } ?? .null, .blob(p.contentHash),
                            ]
                        }
                    )
                    try sqlBindExec(
                        db: db,
                        sql: "INSERT OR REPLACE INTO meaning_files (filename, source_modified) VALUES (?, ?)",
                        bindings: [.text(filename), .double(built.modified)]
                    )
                } else {
                    try sqlBindExec(db: db, sql: "DELETE FROM meaning_files WHERE filename = ?", bindings: [.text(filename)])
                }
                try bumpGenerationLocked()
                try sqlExecOrThrow(db: db, sql: "COMMIT")
            } catch {
                sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                throw error
            }
        }
    }

    /// Passages for one file as the word index has it now, or nil when the
    /// file is not in the word index.
    private func readPassagesLocked(filename: String, kind: ContextKind, meetingTitle: String?) throws -> (passages: [MeaningPassage], modified: Double)? {
        switch kind {
        case .meeting:
            var header: (date: String, datetime: String, modified: Double)?
            try rowsLocked("SELECT date, datetime, json_modified_at FROM meetings WHERE filename = ?", [.text(filename)]) { stmt in
                header = (sqlColText(stmt, 0), sqlColText(stmt, 1), sqlite3_column_double(stmt, 2))
            }
            guard let header else { return nil }
            var summaryColumn: String?
            try rowsLocked("SELECT title FROM meeting_summary_documents WHERE filename = ?", [.text(filename)]) { stmt in
                summaryColumn = sqlColText(stmt, 0)
            }
            // The summary document's title column is the title, then the
            // prose on the next line.
            let parts = summaryColumn?.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init) ?? []
            var turns: [MeaningPassageBuilder.MeetingTurn] = []
            try rowsLocked(
                "SELECT speaker_name, utterance_start, text FROM utterances WHERE filename = ? ORDER BY rowid",
                [.text(filename)]
            ) { stmt in
                turns.append(.init(speaker: sqlColText(stmt, 0), start: sqlite3_column_double(stmt, 1), text: sqlColText(stmt, 2)))
            }
            let passages = MeaningPassageBuilder.meeting(
                filename: filename,
                date: header.date,
                datetime: header.datetime,
                title: MeaningPassageRules.realTitle([meetingTitle, parts.first], filename: filename),
                summary: parts.count > 1 ? parts[1] : nil,
                turns: turns
            )
            return (passages, header.modified)
        case .dictation, .writing:
            let days = kind == .writing ? "writing_days" : "dictation_days"
            let entriesTable = kind == .writing ? "writing_entries" : "dictation_entries"
            let delivery = kind == .writing ? "NULL" : "delivery"
            var header: (date: String, modified: Double)?
            try rowsLocked("SELECT date, json_modified_at FROM \(days) WHERE filename = ?", [.text(filename)]) { stmt in
                header = (sqlColText(stmt, 0), sqlite3_column_double(stmt, 1))
            }
            guard let header else { return nil }
            var entries: [MeaningPassageBuilder.Entry] = []
            try rowsLocked(
                "SELECT entry_id, title, created_at, text, source_app_name, \(delivery) FROM \(entriesTable) WHERE filename = ? ORDER BY rowid",
                [.text(filename)]
            ) { stmt in
                entries.append(.init(
                    entryId: sqlColText(stmt, 0), title: sqlColText(stmt, 1), createdAt: sqlColText(stmt, 2),
                    text: sqlColText(stmt, 3), sourceAppName: sqlColTextOptional(stmt, 4), delivery: sqlColTextOptional(stmt, 5)
                ))
            }
            return (MeaningPassageBuilder.entries(kind: kind, filename: filename, date: header.date, entries: entries), header.modified)
        case .all:
            return nil
        }
    }

    /// Forgets the passages of files that left the word index.
    func removePassages(filenames: [String]) throws {
        guard !filenames.isEmpty else { return }
        try queue.sync {
            guard let db = connection() else { throw MCPIndexError.databaseOpenFailed("meaning index") }
            try sqlExecOrThrow(db: db, sql: "BEGIN IMMEDIATE")
            do {
                for filename in filenames {
                    try sqlBindExec(db: db, sql: "DELETE FROM meaning_passages WHERE filename = ?", bindings: [.text(filename)])
                    try sqlBindExec(db: db, sql: "DELETE FROM meaning_files WHERE filename = ?", bindings: [.text(filename)])
                }
                try bumpGenerationLocked()
                try sqlExecOrThrow(db: db, sql: "COMMIT")
            } catch {
                sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                throw error
            }
        }
    }

    /// Drops vectors no passage uses, and vectors of another embedder
    /// identity not written for `staleAfter` seconds (an older helper still
    /// running may be using them until then).
    func pruneVectors(identity: String, now: Int64, staleAfter: Int64) throws {
        try queue.sync {
            guard let db = connection() else { return }
            try sqlExecOrThrow(db: db, sql: "DELETE FROM meaning_vectors WHERE hash NOT IN (SELECT hash FROM meaning_passages)")
            try sqlBindExec(
                db: db,
                sql: "DELETE FROM meaning_vectors WHERE identity <> ? AND written_at < ?",
                bindings: [.text(identity), .int(Int(now - staleAfter))]
            )
        }
    }

    func markSynced(at time: Int64) throws {
        try queue.sync {
            guard let db = connection() else { return }
            try sqlExecOrThrow(db: db, sql: "BEGIN IMMEDIATE")
            do {
                try setMetaLocked("synced_at", String(time))
                try sqlExecOrThrow(db: db, sql: "COMMIT")
            } catch {
                sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                throw error
            }
        }
    }

    // MARK: - Vectors (writer only)

    struct PendingDocument {
        let hash: Data
        let document: EmbeddingDocument
    }

    /// Up to `limit` distinct passages with no vector for `identity`, newest
    /// day first, skipping `excluding`.
    func passagesWithoutVectors(identity: String, limit: Int, excluding: Set<Data> = []) throws -> [PendingDocument] {
        try queue.sync {
            var pending: [PendingDocument] = []
            let sql = """
                SELECT p.hash, MAX(p.title), MAX(p.text) FROM meaning_passages p
                WHERE NOT EXISTS (SELECT 1 FROM meaning_vectors v WHERE v.hash = p.hash AND v.identity = ?)
                GROUP BY p.hash ORDER BY MAX(p.date) DESC, MIN(p.id) LIMIT ?
                """
            try rowsLocked(sql, [.text(identity), .int(limit + excluding.count)]) { stmt in
                guard pending.count < limit else { return }
                let hash = Self.blob(stmt, 0)
                guard !excluding.contains(hash) else { return }
                pending.append(PendingDocument(
                    hash: hash, document: EmbeddingDocument(title: sqlColTextOptional(stmt, 1), text: sqlColText(stmt, 2))
                ))
            }
            return pending
        }
    }

    func writeVectors(_ vectors: [(hash: Data, vector: [Float])], identity: String, at time: Int64) throws {
        guard !vectors.isEmpty else { return }
        try queue.sync {
            guard let db = connection() else { throw MCPIndexError.databaseOpenFailed("meaning index") }
            try sqlExecOrThrow(db: db, sql: "BEGIN IMMEDIATE")
            do {
                try sqlBindExecRows(
                    db: db,
                    sql: "INSERT OR REPLACE INTO meaning_vectors (hash, identity, vec, written_at) VALUES (?, ?, ?, ?)",
                    rows: vectors.map { [.blob($0.hash), .text(identity), .blob(VectorMath.blob(from: $0.vector)), .int(Int(time))] }
                )
                try bumpGenerationLocked()
                try sqlExecOrThrow(db: db, sql: "COMMIT")
            } catch {
                sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                throw error
            }
        }
    }

    // MARK: - Reads (any process)

    /// Changes whenever any process writes the meaning tables; nil before
    /// the first pass created them.
    func generation() -> Int64? {
        queue.sync { metaValueLocked("generation").flatMap(Int64.init) }
    }

    /// Every passage with its vector for `identity` (if it has one), for
    /// scanning in memory. Nil when the tables do not exist yet.
    func loadSnapshot(identity: String, dimensions: Int) -> MeaningSnapshot? {
        queue.sync {
            guard let db = connection() else { return nil }
            // One read transaction, so the generation matches the rows.
            guard sqlite3_exec(db, "BEGIN DEFERRED", nil, nil, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_exec(db, "COMMIT", nil, nil, nil) }
            guard let generation = metaValueLocked("generation").flatMap(Int64.init) else { return nil }
            var builder = MeaningSnapshot.Builder(generation: generation, identityKey: identity, dimensions: dimensions)
            builder.synced = metaValueLocked("synced_at") != nil
            let sql = """
                SELECT p.id, p.kind, p.filename, p.entry_id, p.ordinal, p.date, p.datetime, p.title, p.text,
                       p.turns, p.is_summary, p.app, p.delivery, p.label, v.vec
                FROM meaning_passages p
                LEFT JOIN meaning_vectors v ON v.hash = p.hash AND v.identity = ?
                ORDER BY p.id
                """
            let ok = (try? rowsLocked(sql, [.text(identity)]) { stmt in
                let passage = MeaningPassage(
                    kind: ContextKind(rawValue: sqlColText(stmt, 1)) ?? .meeting,
                    filename: sqlColText(stmt, 2),
                    entryId: sqlColTextOptional(stmt, 3),
                    ordinal: Int(sqlite3_column_int64(stmt, 4)),
                    date: sqlColText(stmt, 5),
                    datetime: sqlColText(stmt, 6),
                    title: sqlColTextOptional(stmt, 7),
                    text: sqlColText(stmt, 8),
                    turns: sqlColTextOptional(stmt, 9).map(Self.decodeTurns) ?? [],
                    isSummary: sqlite3_column_int64(stmt, 10) != 0,
                    sourceAppName: sqlColTextOptional(stmt, 11),
                    delivery: sqlColTextOptional(stmt, 12),
                    label: sqlColTextOptional(stmt, 13)
                )
                let vector = sqlite3_column_type(stmt, 14) == SQLITE_NULL ? nil : VectorMath.vector(from: Self.blob(stmt, 14))
                builder.append(id: sqlite3_column_int64(stmt, 0), passage: passage, vector: vector)
            }) != nil
            return ok ? builder.build() : nil
        }
    }

    /// Ids of the passages that hold an FTS5 match expression.
    func passageIDs(matching expression: String) -> Set<Int64> {
        queue.sync {
            var ids: Set<Int64> = []
            try? rowsLocked("SELECT rowid FROM meaning_passages_fts WHERE meaning_passages_fts MATCH ?", [.text(expression)]) { stmt in
                ids.insert(sqlite3_column_int64(stmt, 0))
            }
            return ids
        }
    }

    // MARK: - Plumbing (on `queue`)

    private func metaValueLocked(_ key: String) -> String? {
        var value: String?
        try? rowsLocked("SELECT value FROM meaning_meta WHERE key = ?", [.text(key)]) { stmt in
            value = sqlColText(stmt, 0)
        }
        return value
    }

    private func setMetaLocked(_ key: String, _ value: String) throws {
        try sqlBindExec(db: db, sql: "INSERT OR REPLACE INTO meaning_meta (key, value) VALUES (?, ?)", bindings: [.text(key), .text(value)])
    }

    private func bumpGenerationLocked() throws {
        try sqlExecOrThrow(db: db, sql: """
            INSERT INTO meaning_meta (key, value) VALUES ('generation', '1')
            ON CONFLICT(key) DO UPDATE SET value = CAST(CAST(value AS INTEGER) + 1 AS TEXT)
            """)
    }

    /// Steps `sql`, calling `row` per result row. A missing table throws
    /// quietly (no log line): readers run before the first pass made them.
    private func rowsLocked(_ sql: String, _ bindings: [SQLBinding], row: (OpaquePointer?) -> Void) throws {
        guard let db = connection() else { throw MCPIndexError.databaseOpenFailed("meaning index") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            throw MCPIndexError.queryFailed(sqlDBError(db))
        }
        defer { sqlite3_finalize(stmt) }
        for (index, binding) in bindings.enumerated() {
            sqlBind(stmt: stmt, index: Int32(index + 1), value: binding)
        }
        while true {
            let status = sqlite3_step(stmt)
            if status == SQLITE_ROW { row(stmt); continue }
            if status == SQLITE_DONE { return }
            throw MCPIndexError.queryFailed(sqlDBError(db))
        }
    }

    private static func blob(_ stmt: OpaquePointer?, _ column: Int32) -> Data {
        guard let pointer = sqlite3_column_blob(stmt, column) else { return Data() }
        return Data(bytes: pointer, count: Int(sqlite3_column_bytes(stmt, column)))
    }

    // Turns are stored as speaker, start and text joined by unit and record
    // separators: cheaper to read back than JSON for thousands of passages.
    private static let fieldSeparator: Character = "\u{1F}"
    private static let recordSeparator: Character = "\u{1E}"

    static func encode(_ turns: [MeaningPassage.Turn]) -> String {
        func clean(_ text: String) -> String {
            String(text.map { $0 == fieldSeparator || $0 == recordSeparator ? " " : $0 })
        }
        return turns.map { "\(clean($0.speaker))\(fieldSeparator)\($0.start)\(fieldSeparator)\(clean($0.text))" }
            .joined(separator: String(recordSeparator))
    }

    static func decodeTurns(_ stored: String) -> [MeaningPassage.Turn] {
        stored.split(separator: recordSeparator, omittingEmptySubsequences: true).compactMap { record in
            let fields = record.split(separator: fieldSeparator, maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3 else { return nil }
            return MeaningPassage.Turn(speaker: String(fields[0]), start: Double(fields[1]) ?? 0, text: String(fields[2]))
        }
    }
}
