import Foundation
import SQLite3

/// The meaning index on disk: passages cut from the word index's rows, their
/// text (in its own table, with a full-text index for the word-share bonus),
/// their vectors, and the passages the embedding process refused.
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
/// read and every read returns empty. Reads are at the end of this file.
final class MeaningStore: @unchecked Sendable {
    /// Bump to drop and rebuild every meaning table (the word index is never
    /// touched). 2: text in its own table, vector write order, refusals.
    static let schemaVersion = 2

    static let tables = [
        "meaning_texts_fts", "meaning_passages_fts", "meaning_texts", "meaning_passages",
        "meaning_vectors", "meaning_refused", "meaning_files", "meaning_meta",
    ]

    private let dbPath: URL
    private var db: OpaquePointer?
    private var openFailed = false
    let queue = DispatchQueue(label: "com.transcripted.mcp.meaning", qos: .utility)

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
    func connection() -> OpaquePointer? {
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
    /// their schema version changed, and empties the passages when the
    /// passage rules changed (they are cut again; a vector is named by a
    /// hash that includes the rules version, so old ones are pruned).
    /// Returns false when a newer helper set up these tables: this one then
    /// reads them but never writes.
    @discardableResult
    func prepareSchema() throws -> Bool {
        try queue.sync {
            guard let db = connection() else { throw MCPIndexError.databaseOpenFailed("meaning index") }
            for legacy in ["utterance_vectors", "dictation_entry_vectors", "embedding_cache", "embedding_meta"] {
                try sqlExecOrThrow(db: db, sql: "DROP TABLE IF EXISTS \(legacy)")
            }
            let stored = metaValueLocked("schema").flatMap(Int.init)
            if let stored, stored > Self.schemaVersion { return false }
            if stored != Self.schemaVersion {
                try inWriteTransaction(db) {
                    for table in Self.tables { try sqlExecOrThrow(db: db, sql: "DROP TABLE IF EXISTS \(table)") }
                    try createTablesLocked(db)
                    try setMetaLocked("schema", String(Self.schemaVersion))
                    // Names this copy of the tables, so a reader never mixes
                    // what it loaded before a rebuild with what came after.
                    try setMetaLocked("epoch", UUID().uuidString)
                    try bumpLocked(passages: true)
                }
            } else {
                try createTablesLocked(db)
            }
            let rules = metaValueLocked("rules").flatMap(Int.init)
            if let rules, rules > MeaningPassageRules.version { return false }
            if rules != MeaningPassageRules.version {
                try inWriteTransaction(db) {
                    try sqlExecOrThrow(db: db, sql: "DELETE FROM meaning_texts")
                    try sqlExecOrThrow(db: db, sql: "DELETE FROM meaning_passages")
                    try sqlExecOrThrow(db: db, sql: "DELETE FROM meaning_files")
                    // Not synced until every file is cut again.
                    try sqlExecOrThrow(db: db, sql: "DELETE FROM meaning_meta WHERE key = 'synced_at'")
                    try setMetaLocked("rules", String(MeaningPassageRules.version))
                    try bumpLocked(passages: true)
                }
            }
            return true
        }
    }

    private func createTablesLocked(_ db: OpaquePointer) throws {
        let statements = [
            "CREATE TABLE IF NOT EXISTS meaning_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)",
            "CREATE TABLE IF NOT EXISTS meaning_files (filename TEXT PRIMARY KEY, source_modified REAL NOT NULL)",
            // What ranking needs, small enough to scan into memory.
            """
            CREATE TABLE IF NOT EXISTS meaning_passages (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                filename TEXT NOT NULL,
                kind TEXT NOT NULL,
                entry_id TEXT,
                ordinal INTEGER NOT NULL,
                date TEXT NOT NULL,
                datetime TEXT NOT NULL,
                is_summary INTEGER NOT NULL DEFAULT 0,
                chars INTEGER NOT NULL,
                speakers TEXT,
                hash BLOB NOT NULL
            )
            """,
            "CREATE INDEX IF NOT EXISTS idx_meaning_passages_filename ON meaning_passages(filename)",
            "CREATE INDEX IF NOT EXISTS idx_meaning_passages_hash ON meaning_passages(hash)",
            // What is shown and embedded, read by id for the few results returned.
            """
            CREATE TABLE IF NOT EXISTS meaning_texts (
                id INTEGER PRIMARY KEY,
                title TEXT,
                text TEXT NOT NULL,
                turns TEXT,
                label TEXT,
                app TEXT,
                delivery TEXT
            )
            """,
            """
            CREATE VIRTUAL TABLE IF NOT EXISTS meaning_texts_fts USING fts5(
                text, content='meaning_texts', content_rowid='id', tokenize='porter unicode61'
            )
            """,
            """
            CREATE TRIGGER IF NOT EXISTS meaning_texts_ai AFTER INSERT ON meaning_texts BEGIN
                INSERT INTO meaning_texts_fts(rowid, text) VALUES (new.id, new.text);
            END
            """,
            """
            CREATE TRIGGER IF NOT EXISTS meaning_texts_ad AFTER DELETE ON meaning_texts BEGIN
                INSERT INTO meaning_texts_fts(meaning_texts_fts, rowid, text) VALUES ('delete', old.id, old.text);
            END
            """,
            """
            CREATE TABLE IF NOT EXISTS meaning_vectors (
                hash BLOB NOT NULL,
                identity TEXT NOT NULL,
                vec BLOB NOT NULL,
                written_at INTEGER NOT NULL,
                seq INTEGER NOT NULL,
                PRIMARY KEY (hash, identity)
            ) WITHOUT ROWID
            """,
            "CREATE INDEX IF NOT EXISTS idx_meaning_vectors_seq ON meaning_vectors(identity, seq)",
            """
            CREATE TABLE IF NOT EXISTS meaning_refused (
                hash BLOB NOT NULL,
                identity TEXT NOT NULL,
                attempts INTEGER NOT NULL,
                last_at INTEGER NOT NULL,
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

    /// Changes when a file enters, leaves or changes in the word index; one
    /// cheap query, so a pass can ask between batches.
    func lexicalSignature() throws -> String {
        try queue.sync {
            var signature = ""
            let sql = """
                SELECT (SELECT COUNT(*) FROM meetings) + (SELECT COUNT(*) FROM dictation_days) + (SELECT COUNT(*) FROM writing_days),
                       (SELECT TOTAL(json_modified_at) FROM meetings) + (SELECT TOTAL(json_modified_at) FROM dictation_days)
                         + (SELECT TOTAL(json_modified_at) FROM writing_days),
                       MAX((SELECT IFNULL(MAX(json_modified_at), 0) FROM meetings), (SELECT IFNULL(MAX(json_modified_at), 0) FROM dictation_days),
                           (SELECT IFNULL(MAX(json_modified_at), 0) FROM writing_days))
                """
            try rowsLocked(sql, []) { stmt in
                signature = "\(sqlite3_column_int64(stmt, 0))|\(sqlite3_column_double(stmt, 1))|\(sqlite3_column_double(stmt, 2))"
            }
            return signature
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

    /// Every file that has passages, read from the passages themselves, so
    /// passages whose stamp row is gone are still found and removed.
    func passageFiles() throws -> Set<String> {
        try queue.sync {
            var files: Set<String> = []
            try rowsLocked("SELECT DISTINCT filename FROM meaning_passages", []) { stmt in
                files.insert(sqlColText(stmt, 0))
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
            try inWriteTransaction(db) {
                let built = try readPassagesLocked(filename: filename, kind: kind, meetingTitle: meetingTitle)
                try deletePassagesLocked(db, filename: filename)
                if let built {
                    try insertLocked(db, passages: built.passages)
                    try sqlBindExec(
                        db: db,
                        sql: "INSERT OR REPLACE INTO meaning_files (filename, source_modified) VALUES (?, ?)",
                        bindings: [.text(filename), .double(built.modified)]
                    )
                }
                try bumpLocked(passages: true)
            }
        }
    }

    private func deletePassagesLocked(_ db: OpaquePointer, filename: String) throws {
        try sqlBindExec(
            db: db,
            sql: "DELETE FROM meaning_texts WHERE id IN (SELECT id FROM meaning_passages WHERE filename = ?)",
            bindings: [.text(filename)]
        )
        try sqlBindExec(db: db, sql: "DELETE FROM meaning_passages WHERE filename = ?", bindings: [.text(filename)])
        try sqlBindExec(db: db, sql: "DELETE FROM meaning_files WHERE filename = ?", bindings: [.text(filename)])
    }

    private func insertLocked(_ db: OpaquePointer, passages: [MeaningPassage]) throws {
        for p in passages {
            try sqlBindExec(
                db: db,
                sql: """
                    INSERT INTO meaning_passages (filename, kind, entry_id, ordinal, date, datetime, is_summary, chars, speakers, hash)
                    VALUES (?,?,?,?,?,?,?,?,?,?)
                    """,
                bindings: [
                    .text(p.filename), .text(p.kind.rawValue), p.entryId.map { .text($0) } ?? .null, .int(p.ordinal),
                    .text(p.date), .text(p.datetime), .int(p.isSummary ? 1 : 0), .int(p.characterCount),
                    p.turns.isEmpty ? .null : .text(Self.encode(speakers: p.speakerWords)), .blob(p.contentHash),
                ]
            )
            let id = sqlite3_last_insert_rowid(db)
            try sqlBindExec(
                db: db,
                sql: "INSERT INTO meaning_texts (id, title, text, turns, label, app, delivery) VALUES (?,?,?,?,?,?,?)",
                bindings: [
                    .int(Int(id)), p.title.map { .text($0) } ?? .null, .text(p.text),
                    p.turns.isEmpty ? .null : .text(Self.encode(p.turns)), p.label.map { .text($0) } ?? .null,
                    p.sourceAppName.map { .text($0) } ?? .null, p.delivery.map { .text($0) } ?? .null,
                ]
            )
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

    /// Forgets the passages (and their text) of these files.
    func removePassages(filenames: [String]) throws {
        guard !filenames.isEmpty else { return }
        try queue.sync {
            guard let db = connection() else { throw MCPIndexError.databaseOpenFailed("meaning index") }
            try inWriteTransaction(db) {
                for filename in filenames { try deletePassagesLocked(db, filename: filename) }
                try bumpLocked(passages: true)
            }
        }
    }

    /// Drops vectors and refusals no passage uses, and those of another
    /// embedder identity not written for `staleAfter` seconds (an older
    /// helper still running may be using them until then).
    func pruneVectors(identity: String, now: Int64, staleAfter: Int64) throws {
        try queue.sync {
            guard let db = connection() else { return }
            try sqlExecOrThrow(db: db, sql: "DELETE FROM meaning_vectors WHERE hash NOT IN (SELECT hash FROM meaning_passages)")
            try sqlExecOrThrow(db: db, sql: "DELETE FROM meaning_refused WHERE hash NOT IN (SELECT hash FROM meaning_passages)")
            for table in ["meaning_vectors", "meaning_refused"] {
                let column = table == "meaning_vectors" ? "written_at" : "last_at"
                try sqlBindExec(
                    db: db,
                    sql: "DELETE FROM \(table) WHERE identity <> ? AND \(column) < ?",
                    bindings: [.text(identity), .int(Int(now - staleAfter))]
                )
            }
        }
    }

    func markSynced(at time: Int64) throws {
        try queue.sync {
            guard let db = connection() else { return }
            try inWriteTransaction(db) {
                try setMetaLocked("synced_at", String(time))
                try bumpLocked(passages: false)
            }
        }
    }

    // MARK: - Vectors (writer only)

    private static func kindFilter(_ enabledKinds: Set<ContextKind>) -> (placeholders: String, bindings: [SQLBinding])? {
        let allowed = enabledKinds.filter { $0 != .all }.map(\.rawValue).sorted()
        guard !allowed.isEmpty else { return nil }
        return (allowed.map { _ in "?" }.joined(separator: ", "), allowed.map { .text($0) })
    }

    /// Distinct passage hashes for `enabledKinds` without a vector for `identity`.
    func pendingHashes(
        identity: String, maxAttempts: Int, refusedBefore: Int64,
        enabledKinds: Set<ContextKind> = [.meeting, .dictation, .writing]
    ) throws -> [Data] {
        guard let filter = Self.kindFilter(enabledKinds) else { return [] }
        return try queue.sync {
            var hashes: [Data] = []
            let sql = """
                SELECT p.hash FROM meaning_passages p
                WHERE p.kind IN (\(filter.placeholders))
                  AND NOT EXISTS (SELECT 1 FROM meaning_vectors v WHERE v.hash = p.hash AND v.identity = ?)
                  AND NOT EXISTS (SELECT 1 FROM meaning_refused r WHERE r.hash = p.hash AND r.identity = ? AND (r.attempts >= ? OR r.last_at > ?))
                GROUP BY p.hash ORDER BY MAX(p.date) DESC, MIN(p.id)
                """
            let bindings = filter.bindings + [.text(identity), .text(identity), .int(maxAttempts), .int(Int(refusedBefore))]
            try rowsLocked(sql, bindings) { hashes.append(Self.blob($0, 0)) }
            return hashes
        }
    }

    /// Lightweight count of embedded vs total passages for the given enabled sources.
    func passageProgress(
        identity: String, maxAttempts: Int,
        enabledKinds: Set<ContextKind> = [.meeting, .dictation, .writing]
    ) throws -> (embedded: Int, total: Int) {
        guard let filter = Self.kindFilter(enabledKinds) else { return (0, 0) }
        return try queue.sync {
            let sql = """
                SELECT COUNT(*),
                       SUM(CASE WHEN EXISTS (SELECT 1 FROM meaning_vectors v WHERE v.hash = p.hash AND v.identity = ?)
                                 OR EXISTS (SELECT 1 FROM meaning_refused r WHERE r.hash = p.hash AND r.identity = ? AND r.attempts >= ?)
                           THEN 1 ELSE 0 END)
                FROM meaning_passages p WHERE p.kind IN (\(filter.placeholders))
                """
            var total = 0, done = 0
            try rowsLocked(sql, [.text(identity), .text(identity), .int(maxAttempts)] + filter.bindings) { stmt in
                total = Int(sqlite3_column_int64(stmt, 0))
                done = Int(sqlite3_column_int64(stmt, 1))
            }
            return (done, total)
        }
    }

    /// True when some passage in `enabledKinds` was refused fewer than `maxAttempts` times.
    func refusalsWaiting(
        identity: String, maxAttempts: Int,
        enabledKinds: Set<ContextKind> = [.meeting, .dictation, .writing]
    ) throws -> Bool {
        guard let filter = Self.kindFilter(enabledKinds) else { return false }
        return try queue.sync {
            var waiting = false
            let sql = """
                SELECT 1 FROM meaning_refused r WHERE r.identity = ? AND r.attempts < ?
                AND EXISTS (SELECT 1 FROM meaning_passages p WHERE p.hash = r.hash AND p.kind IN (\(filter.placeholders))) LIMIT 1
                """
            try rowsLocked(sql, [.text(identity), .int(maxAttempts)] + filter.bindings) { _ in waiting = true }
            return waiting
        }
    }

    struct PendingDocument {
        let hash: Data
        let document: EmbeddingDocument
    }

    /// The text to embed for each hash still held by a passage, in order.
    func documents(for hashes: [Data]) throws -> [PendingDocument] {
        try queue.sync {
            var found: [PendingDocument] = []
            for hash in hashes {
                try rowsLocked(
                    "SELECT t.title, t.text FROM meaning_passages p JOIN meaning_texts t ON t.id = p.id WHERE p.hash = ? LIMIT 1",
                    [.blob(hash)]
                ) { stmt in
                    found.append(PendingDocument(
                        hash: hash, document: EmbeddingDocument(title: sqlColTextOptional(stmt, 0), text: sqlColText(stmt, 1))
                    ))
                }
            }
            return found
        }
    }

    /// Stores vectors under the next write number, so readers load only the
    /// vectors written since their last look.
    func writeVectors(_ vectors: [(hash: Data, vector: [Float])], identity: String, at time: Int64) throws {
        guard !vectors.isEmpty else { return }
        try queue.sync {
            guard let db = connection() else { throw MCPIndexError.databaseOpenFailed("meaning index") }
            try inWriteTransaction(db) {
                let seq = (metaValueLocked("vector_seq").flatMap(Int.init) ?? 0) + 1
                try setMetaLocked("vector_seq", String(seq))
                try sqlBindExecRows(
                    db: db,
                    sql: "INSERT OR REPLACE INTO meaning_vectors (hash, identity, vec, written_at, seq) VALUES (?, ?, ?, ?, ?)",
                    rows: vectors.map { [.blob($0.hash), .text(identity), .blob(VectorMath.blob(from: $0.vector)), .int(Int(time)), .int(seq)] }
                )
                try sqlBindExecRows(
                    db: db,
                    sql: "DELETE FROM meaning_refused WHERE hash = ? AND identity = ?",
                    rows: vectors.map { [.blob($0.hash), .text(identity)] }
                )
                try bumpLocked(passages: false)
            }
        }
    }

    /// Counts one more refusal for each hash.
    func recordRefusals(_ hashes: [Data], identity: String, at time: Int64) throws {
        guard !hashes.isEmpty else { return }
        try queue.sync {
            guard let db = connection() else { throw MCPIndexError.databaseOpenFailed("meaning index") }
            try inWriteTransaction(db) {
                try sqlBindExecRows(
                    db: db,
                    sql: """
                        INSERT INTO meaning_refused (hash, identity, attempts, last_at) VALUES (?, ?, 1, ?)
                        ON CONFLICT(hash, identity) DO UPDATE SET attempts = attempts + 1, last_at = excluded.last_at
                        """,
                    rows: hashes.map { [.blob($0), .text(identity), .int(Int(time))] }
                )
                try bumpLocked(passages: false)
            }
        }
    }

    // MARK: - Plumbing (on `queue`)

    func metaValueLocked(_ key: String) -> String? {
        var value: String?
        try? rowsLocked("SELECT value FROM meaning_meta WHERE key = ?", [.text(key)]) { stmt in
            value = sqlColText(stmt, 0)
        }
        return value
    }

    private func setMetaLocked(_ key: String, _ value: String) throws {
        try sqlBindExec(db: db, sql: "INSERT OR REPLACE INTO meaning_meta (key, value) VALUES (?, ?)", bindings: [.text(key), .text(value)])
    }

    /// `generation` changes on every write; `passages_generation` only when
    /// passages were added or removed (readers then reload the passage list,
    /// otherwise only the new vectors).
    private func bumpLocked(passages: Bool) throws {
        for key in passages ? ["generation", "passages_generation"] : ["generation"] {
            try sqlBindExec(db: db, sql: """
                INSERT INTO meaning_meta (key, value) VALUES (?, '1')
                ON CONFLICT(key) DO UPDATE SET value = CAST(CAST(value AS INTEGER) + 1 AS TEXT)
                """, bindings: [.text(key)])
        }
    }

    private func inWriteTransaction(_ db: OpaquePointer, _ body: () throws -> Void) throws {
        try sqlExecOrThrow(db: db, sql: "BEGIN IMMEDIATE")
        do {
            try body()
            try sqlExecOrThrow(db: db, sql: "COMMIT")
        } catch {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    /// Steps `sql`, calling `row` per result row. A missing table throws
    /// quietly (no log line): readers run before the first pass made them.
    func rowsLocked(_ sql: String, _ bindings: [SQLBinding], row: (OpaquePointer?) -> Void) throws {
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

    static func blob(_ stmt: OpaquePointer?, _ column: Int32) -> Data {
        guard let pointer = sqlite3_column_blob(stmt, column) else { return Data() }
        return Data(bytes: pointer, count: Int(sqlite3_column_bytes(stmt, column)))
    }

    // Turns are stored as speaker, start and text joined by unit and record
    // separators: cheaper to read back than JSON.
    static let fieldSeparator: Character = "\u{1F}"
    static let recordSeparator: Character = "\u{1E}"

    private static func clean(_ text: String) -> String {
        String(text.map { $0 == fieldSeparator || $0 == recordSeparator ? " " : $0 })
    }

    static func encode(_ turns: [MeaningPassage.Turn]) -> String {
        turns.map { "\(clean($0.speaker))\(fieldSeparator)\($0.start)\(fieldSeparator)\(clean($0.text))" }
            .joined(separator: String(recordSeparator))
    }

    static func decodeTurns(_ stored: String) -> [MeaningPassage.Turn] {
        stored.split(separator: recordSeparator, omittingEmptySubsequences: true).compactMap { record in
            let fields = record.split(separator: fieldSeparator, maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3 else { return nil }
            return MeaningPassage.Turn(speaker: String(fields[0]), start: Double(fields[1]) ?? 0, text: String(fields[2]))
        }
    }

    static func encode(speakers: [(speaker: String, words: Int)]) -> String {
        speakers.map { "\(clean($0.speaker))\(fieldSeparator)\($0.words)" }.joined(separator: String(recordSeparator))
    }

    static func decodeSpeakers(_ stored: String) -> [(speaker: String, words: Int)] {
        stored.split(separator: recordSeparator, omittingEmptySubsequences: true).compactMap { record in
            let fields = record.split(separator: fieldSeparator, maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2 else { return nil }
            return (String(fields[0]), Int(fields[1]) ?? 0)
        }
    }
}

// MARK: - Reads (any process)

// Reads of the meaning tables, by any helper process. Missing tables read as
// empty (or nil), never as an error.

extension MeaningStore {
    /// Changes whenever any process writes the meaning tables; nil before
    /// the first pass created them.
    func generation() -> Int64? {
        queue.sync { metaValueLocked("generation").flatMap(Int64.init) }
    }

    /// Brings `snapshot` up to date with the tables in place, or loads it
    /// fresh when it is nil or from another copy of the tables. Only what
    /// changed is read: new vectors by write number, and the passage list
    /// (without text) only when passages were added or removed. Sets it to
    /// nil when the tables do not exist yet. `maxAttempts` refusals make a
    /// passage done for good. The caller must hold the only copy, so the
    /// vectors are never copied.
    func refresh(_ snapshot: inout MeaningSnapshot?, identity: String, dimensions: Int, maxAttempts: Int) {
        var working = snapshot
        snapshot = nil
        queue.sync {
            guard let db = connection() else { working = nil; return }
            // One read transaction, so the generation matches the rows.
            guard sqlite3_exec(db, "BEGIN DEFERRED", nil, nil, nil) == SQLITE_OK else { working = nil; return }
            defer { sqlite3_exec(db, "COMMIT", nil, nil, nil) }
            guard let generation = metaValueLocked("generation").flatMap(Int64.init),
                  let epoch = metaValueLocked("epoch") else { working = nil; return }
            if let current = working, current.epoch == epoch, current.identityKey == identity, current.generation == generation {
                return
            }
            let passagesGeneration = metaValueLocked("passages_generation").flatMap(Int64.init) ?? 0
            if let current = working,
               current.epoch != epoch || current.identityKey != identity || current.dimensions != dimensions || current.needsCompaction {
                working = nil
            }
            var next = working ?? MeaningSnapshot(epoch: epoch, identityKey: identity, dimensions: dimensions)
            working = nil
            do {
                if next.passagesGeneration != passagesGeneration {
                    next.setPassages(try passageRowsLocked(), stamps: try fileStampsLocked())
                    next.passagesGeneration = passagesGeneration
                }
                try rowsLocked(
                    "SELECT hash, vec, seq FROM meaning_vectors WHERE identity = ? AND seq > ? ORDER BY seq",
                    [.text(identity), .int(Int(next.vectorSeq))]
                ) { stmt in
                    next.addVector(
                        hash: Self.blob(stmt, 0), bytes: sqlite3_column_blob(stmt, 1),
                        count: Int(sqlite3_column_bytes(stmt, 1)), seq: sqlite3_column_int64(stmt, 2)
                    )
                }
                var refused: Set<Data> = []
                try rowsLocked(
                    "SELECT hash FROM meaning_refused WHERE identity = ? AND attempts >= ?",
                    [.text(identity), .int(maxAttempts)]
                ) { stmt in
                    refused.insert(Self.blob(stmt, 0))
                }
                next.setRefused(refused)
            } catch {
                return
            }
            next.resolve()
            next.synced = metaValueLocked("synced_at") != nil
            next.generation = generation
            working = next
        }
        snapshot = working
    }

    private func passageRowsLocked() throws -> [MeaningSnapshot.PassageRow] {
        var rows: [MeaningSnapshot.PassageRow] = []
        try rowsLocked(
            "SELECT id, kind, filename, entry_id, date, datetime, is_summary, chars, speakers, hash FROM meaning_passages ORDER BY id",
            []
        ) { stmt in
            rows.append(MeaningSnapshot.PassageRow(
                id: sqlite3_column_int64(stmt, 0),
                kind: ContextKind(rawValue: sqlColText(stmt, 1)) ?? .meeting,
                filename: sqlColText(stmt, 2),
                entryId: sqlColTextOptional(stmt, 3),
                date: sqlColText(stmt, 4),
                datetime: sqlColText(stmt, 5),
                isSummary: sqlite3_column_int64(stmt, 6) != 0,
                characters: Int(sqlite3_column_int64(stmt, 7)),
                speakers: sqlColTextOptional(stmt, 8).map(Self.decodeSpeakers) ?? [],
                hash: Self.blob(stmt, 9)
            ))
        }
        return rows
    }

    private func fileStampsLocked() throws -> [String: Double] {
        var stamps: [String: Double] = [:]
        try rowsLocked("SELECT filename, source_modified FROM meaning_files", []) { stmt in
            stamps[sqlColText(stmt, 0)] = sqlite3_column_double(stmt, 1)
        }
        return stamps
    }

    /// Ids of the passages whose text holds an FTS5 match expression.
    func passageIDs(matching expression: String) -> Set<Int64> {
        queue.sync {
            var ids: Set<Int64> = []
            try? rowsLocked("SELECT rowid FROM meaning_texts_fts WHERE meaning_texts_fts MATCH ?", [.text(expression)]) { stmt in
                ids.insert(sqlite3_column_int64(stmt, 0))
            }
            return ids
        }
    }

    /// What a result shows of a passage.
    struct PassageDetail: Equatable {
        let text: String
        let turns: [MeaningPassage.Turn]
        let label: String?
        let sourceAppName: String?
        let delivery: String?
    }

    /// The shown text of a few passages, by id. Ids no longer in the table
    /// are left out.
    func passageDetails(ids: [Int64]) -> [Int64: PassageDetail] {
        guard !ids.isEmpty else { return [:] }
        return queue.sync {
            var details: [Int64: PassageDetail] = [:]
            let placeholders = ids.map { _ in "?" }.joined(separator: ",")
            try? rowsLocked(
                "SELECT id, text, turns, label, app, delivery FROM meaning_texts WHERE id IN (\(placeholders))",
                ids.map { .int(Int($0)) }
            ) { stmt in
                details[sqlite3_column_int64(stmt, 0)] = PassageDetail(
                    text: sqlColText(stmt, 1),
                    turns: sqlColTextOptional(stmt, 2).map(Self.decodeTurns) ?? [],
                    label: sqlColTextOptional(stmt, 3),
                    sourceAppName: sqlColTextOptional(stmt, 4),
                    delivery: sqlColTextOptional(stmt, 5)
                )
            }
            return details
        }
    }
}
