// SpeakerDatabase.swift
// Persistent SQLite database for voice fingerprints.
// Stores speaker embeddings and matches new voices against known speakers.
// One database file per voiceprint model; the vector size is the model's.
// Follows the same SQLite pattern as StatsDatabase.swift.

import Foundation
import SQLite3

@available(macOS 14.0, *)
public final class SpeakerDatabase: @unchecked Sendable {

    struct SQLiteOperationError: Error, LocalizedError {
        let operation: String
        let code: Int32
        let detail: String

        var errorDescription: String? {
            "\(operation) failed (SQLite \(code)): \(detail)"
        }
    }

    var db: OpaquePointer?
    // Thread-safety invariant:
    // - Writes happen only in the open block `init` puts first on `queue`, inside
    //   `openDatabase` (which delegates open/configure to `SQLiteHandle`).
    // - Reads happen only inside `queue.sync { ... }` via the `*Impl` helpers
    //   below. This serializes reader visibility through the queue's memory
    //   barrier, which is why the class can safely be `@unchecked Sendable`
    //   even though this field is a plain `var Bool`.
    // If a new caller reads this outside the queue, add a queue.sync hop.
    var isDatabaseOpen = false
    // Set by best-effort legacy write helpers when they are used inside
    // performMutationBatch. The batch promotes the failure to a thrown error so
    // its caller can roll back related transcript changes.
    var pendingMutationError: SQLiteOperationError?
    // Nesting depth of `refusingStrayCommits`; only the outermost scope owns the commit hook.
    var strayCommitGuardDepth = 0
    let dbPath: URL
    /// Cosine bars of the voiceprint model this database holds (one database file per model).
    /// Used by the decisions made inside the store: the multi-exemplar same-condition bar on
    /// write-back, the duplicate-profile merge bar, and `matchSpeaker`'s guards.
    public let thresholds: SpeakerEmbeddingThresholds
    let queue: DispatchQueue
    private let queueSpecificKey = DispatchSpecificKey<UInt8>()

    var isExecutingOnQueue: Bool {
        DispatchQueue.getSpecific(key: queueSpecificKey) != nil
    }

    /// Public initializer that accepts a custom SQLite path.
    /// Used by tests and by callers that want to store the database outside the default
    /// `CoreStoragePaths.default` layout (e.g. a host app redirecting to its own data dir).
    /// `thresholds` are the bars of the voiceprint model whose vectors this file holds; pass the
    /// diarizer's `activeSpeakerThresholds`. The default is WeSpeaker's.
    public convenience init(path: String, thresholds: SpeakerEmbeddingThresholds = .weSpeaker, adoptCanonicalModelIdentity: Bool = true) {
        self.init(
            path: path,
            thresholds: thresholds,
            adoptCanonicalModelIdentity: adoptCanonicalModelIdentity,
            queue: DispatchQueue(label: "com.transcripted.speakerdb", qos: .utility)
        )
    }

    /// Injecting the queue lets tests hold opening without relying on disk timing.
    init(path: String, thresholds: SpeakerEmbeddingThresholds = .weSpeaker, adoptCanonicalModelIdentity: Bool = true, queue: DispatchQueue) {
        // isDirectory: false so building the URL doesn't stat the disk.
        dbPath = URL(fileURLWithPath: path, isDirectory: false)
        self.thresholds = thresholds
        self.queue = queue
        queue.setSpecific(key: queueSpecificKey, value: 1)
        // The app builds this on the main thread at launch, and opening waits on
        // the disk (APPLE-MACOS-6E). Open on the queue instead: it's the first
        // block there, so every read or write waits for it.
        queue.async { [self] in
            try? FileManager.default.createDirectory(
                at: dbPath.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            openDatabase()
            createTables()
            createVoiceprintIdentity(adoptCanonicalModelIdentity: adoptCanonicalModelIdentity)
        }
    }

    /// Persist the model identity so a copied or renamed database cannot be
    /// mistaken for another 192-dimensional embedding space. Old canonical
    /// app stores are adopted through Core's filename resolver; unknown custom
    /// stores stay unverified instead of guessing from vector length.
    private func createVoiceprintIdentity(adoptCanonicalModelIdentity: Bool) {
        executeSQL("CREATE TABLE IF NOT EXISTS speaker_voiceprint_identity (id INTEGER PRIMARY KEY CHECK(id = 1), model TEXT NOT NULL);")
        guard adoptCanonicalModelIdentity else { return }
        guard let model = SpeakerVoiceprintSelection.Model.allCases.first(where: {
            SpeakerVoiceprintSelection.databaseFileName(forEmbedderIdentifier: $0.embedderIdentifier) == dbPath.lastPathComponent
        }) else { return }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO speaker_voiceprint_identity (id, model) VALUES (1, ?);", -1, &statement, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (model.rawValue as NSString).utf8String, -1, SQLITE_TRANSIENT)
        _ = sqlite3_step(statement)
    }

    /// The database file opened (a missing or unreadable store reads as empty
    /// everywhere else). Lets a reader tell "no saved people" from "can't read".
    public var isReadable: Bool {
        queue.sync { isDatabaseOpen }
    }

    public var voiceprintModel: SpeakerVoiceprintSelection.Model? {
        queue.sync {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT model FROM speaker_voiceprint_identity WHERE id = 1;", -1, &statement, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
            return SpeakerVoiceprintSelection.Model(rawValue: String(cString: text))
        }
    }

    deinit {
        sqlite3_close(db)
    }

    // MARK: - Database Setup

    private func openDatabase() {
        db = SQLiteHandle.open(
            at: dbPath,
            onOpenFailure: { sqliteError in
                AppLogger.speakers.error("Failed to open speaker database — all speaker operations will be skipped", ["path": dbPath.path, "sqlite_error": sqliteError])
            },
            onPragmaFailure: { name, detail in
                AppLogger.speakers.error("PRAGMA failed", ["pragma": name, "detail": detail])
            }
        )
        guard db != nil else {
            isDatabaseOpen = false
            return
        }
        // Security: mark the database open only after all pragmas are applied so any concurrent
        // reader that observes isDatabaseOpen=true is guaranteed to see a fully-configured handle.
        isDatabaseOpen = true

        // Corruption detection: run quick_check to verify database integrity
        switch checkDatabaseIntegrity() {
        case .healthy:
            AppLogger.speakers.info("Opened database", ["path": dbPath.path])
        case .unavailable(let code):
            // Busy or locked is not corruption: keep the handle and never move the store aside.
            AppLogger.speakers.error("Speaker database integrity check could not run — keeping database", ["sqlite_code": "\(code)"])
        case .corrupt:
            AppLogger.speakers.error("CRITICAL: Speaker database corrupt — backing up and recreating", ["path": dbPath.path])
            // Backup corrupt file with timestamp. The -wal and -shm move with it so the backup
            // keeps its uncheckpointed frames and the fresh file never replays the old WAL.
            // Move before closing: closing the last handle truncates the -wal in place.
            let backupName = "speakers_corrupt_\(DateFormattingHelper.formatFilename(Date())).sqlite"
            let backupPath = dbPath.deletingLastPathComponent().appendingPathComponent(backupName)
            let movedMain = SQLiteHandle.quarantineCorruptArtifacts(
                at: dbPath,
                to: backupPath,
                onMoveFailure: { suffix, _ in
                    AppLogger.speakers.error("Failed to move corrupt speaker database file aside", ["suffix": suffix])
                }
            )
            sqlite3_close(db)
            db = nil
            guard movedMain else {
                isDatabaseOpen = false
                AppLogger.speakers.error("Refusing to reopen corrupt speaker database after backup move failed")
                return
            }
            SQLiteHandle.removeSidecars(at: dbPath)
            // Recreate fresh database
            db = SQLiteHandle.open(
                at: dbPath,
                onPragmaFailure: { name, detail in
                    AppLogger.speakers.error("PRAGMA failed", ["pragma": name, "detail": detail])
                }
            )
            if db != nil {
                isDatabaseOpen = true
                AppLogger.speakers.info("Recreated fresh database after corruption recovery")
            } else {
                isDatabaseOpen = false
                AppLogger.speakers.error("Failed to recreate database after corruption recovery")
            }
        }
    }

    enum IntegrityCheckResult: Equatable {
        case healthy
        case corrupt
        /// The check could not run (busy, locked, I/O); not evidence of corruption.
        case unavailable(Int32)
    }

    /// Verify database integrity using PRAGMA quick_check. Only SQLITE_CORRUPT,
    /// SQLITE_NOTADB, or a non-"ok" first row count as corruption.
    private func checkDatabaseIntegrity() -> IntegrityCheckResult {
        guard let db = db else { return .unavailable(SQLITE_MISUSE) }
        func classify(_ code: Int32) -> IntegrityCheckResult {
            let primary = code & 0xFF
            return primary == SQLITE_CORRUPT || primary == SQLITE_NOTADB ? .corrupt : .unavailable(code)
        }
        var stmt: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, "PRAGMA quick_check;", -1, &stmt, nil)
        guard prepared == SQLITE_OK else {
            sqlite3_finalize(stmt)
            return classify(prepared)
        }
        defer { sqlite3_finalize(stmt) }
        let step = sqlite3_step(stmt)
        guard step == SQLITE_ROW else { return classify(step) }
        guard let text = sqlite3_column_text(stmt, 0) else { return .corrupt }
        return String(cString: text) == "ok" ? .healthy : .corrupt
    }

    private func createTables() {
        let sql = """
        CREATE TABLE IF NOT EXISTS speakers (
            id TEXT PRIMARY KEY,
            display_name TEXT,
            name_source TEXT DEFAULT NULL,
            embedding BLOB NOT NULL,
            first_seen TEXT NOT NULL,
            last_seen TEXT NOT NULL,
            call_count INTEGER NOT NULL DEFAULT 1,
            confidence REAL NOT NULL DEFAULT 0.5,
            dispute_count INTEGER NOT NULL DEFAULT 0,
            created_at TEXT DEFAULT CURRENT_TIMESTAMP
        );
        """
        executeSQL(sql)
        FileManager.default.restrictSQLiteArtifactsToOwnerOnly(atPath: dbPath.path)
        migrateSchema()
        createProvenanceTablesImpl()
        createMatchOutcomeTablesImpl()
        createConfirmationTablesImpl()
        createNegativeExemplarTablesImpl()
        createExemplarTablesImpl()
    }

    /// Add columns that may be missing from older databases.
    /// Uses column existence check to avoid false error logs from repeated ALTER TABLE.
    private func migrateSchema() {
        let existingColumns = getColumnNames(table: "speakers")
        if !existingColumns.contains("name_source") {
            executeSQL("ALTER TABLE speakers ADD COLUMN name_source TEXT DEFAULT NULL;")
        }
        if !existingColumns.contains("dispute_count") {
            executeSQL("ALTER TABLE speakers ADD COLUMN dispute_count INTEGER NOT NULL DEFAULT 0;")
        }
    }

    /// Query SQLite for existing column names in a table.
    /// Security: PRAGMA table_info does not support parameter binding, so the table name is
    /// validated against a compile-time allowlist before interpolation to prevent SQL injection.
    private func getColumnNames(table: String) -> Set<String> {
        // Allowlist of known table names — reject anything not in this set
        let allowedTables: Set<String> = ["speakers"]
        guard allowedTables.contains(table) else {
            AppLogger.speakers.error("getColumnNames called with unexpected table name — rejecting", ["table": table])
            return []
        }

        var columns: Set<String> = []
        var statement: OpaquePointer?
        let sql = "PRAGMA table_info(\(table));"
        if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                if let namePtr = sqlite3_column_text(statement, 1) {
                    columns.insert(String(cString: namePtr))
                }
            }
        }
        sqlite3_finalize(statement)
        return columns
    }

    func executeSQL(_ sql: String) {
        var errorMessage: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errorMessage) != SQLITE_OK {
            if let error = errorMessage {
                AppLogger.speakers.error("SQL error", ["detail": String(cString: error)])
                sqlite3_free(errorMessage)
            }
        }
    }

    /// Execute multiple writes atomically — if the app crashes mid-block, all changes are rolled back.
    func transaction(_ block: () throws -> Void) rethrows {
        if sqlite3_exec(db, "BEGIN EXCLUSIVE", nil, nil, nil) != SQLITE_OK {
            AppLogger.speakers.error("Transaction BEGIN EXCLUSIVE failed", ["sqlite_error": dbErrorMessage()])
        }
        do {
            try block()
            if sqlite3_exec(db, "COMMIT", nil, nil, nil) != SQLITE_OK {
                AppLogger.speakers.error("Transaction COMMIT failed", ["sqlite_error": dbErrorMessage()])
            }
        } catch {
            if sqlite3_exec(db, "ROLLBACK", nil, nil, nil) != SQLITE_OK {
                AppLogger.speakers.error("Transaction ROLLBACK failed", ["sqlite_error": dbErrorMessage()])
            }
            throw error
        }
    }

    /// Transaction boundary for writes whose caller must know whether persistence succeeded.
    func throwingTransaction(_ block: () throws -> Void) throws {
        try executeTransactionControl("BEGIN EXCLUSIVE", operation: "begin speaker transaction")

        do {
            try refusingStrayCommits(block)
        } catch {
            rollbackAfterFailure()
            throw error
        }

        do {
            try executeTransactionControl("COMMIT", operation: "commit speaker transaction")
        } catch {
            rollbackAfterFailure()
            throw error
        }
    }

    public func performMutationBatch(_ mutations: () throws -> Void) throws {
        if isExecutingOnQueue {
            pendingMutationError = nil
            defer { pendingMutationError = nil }
            try mutations()
            if let pendingMutationError {
                throw pendingMutationError
            }
            return
        }
        try queue.sync {
            pendingMutationError = nil
            defer { pendingMutationError = nil }
            try throwingTransaction {
                try mutations()
                if let pendingMutationError {
                    throw pendingMutationError
                }
            }
        }
    }

    func recordMutationFailure(operation: String, code: Int32) {
        guard pendingMutationError == nil else { return }
        pendingMutationError = SQLiteOperationError(
            operation: operation,
            code: code,
            detail: dbErrorMessage()
        )
    }

    func prepareStatement(_ sql: String, operation: String) throws -> OpaquePointer? {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard result == SQLITE_OK else {
            sqlite3_finalize(statement)
            throw sqliteOperationError(operation: operation, code: result)
        }
        return statement
    }

    func requireDone(_ statement: OpaquePointer?, operation: String, expectedChanges: Int32? = nil) throws {
        let result = sqlite3_step(statement)
        guard result == SQLITE_DONE else {
            throw sqliteOperationError(operation: operation, code: result)
        }
        if let expectedChanges, sqlite3_changes(db) != expectedChanges {
            throw SQLiteOperationError(
                operation: operation,
                code: SQLITE_NOTFOUND,
                detail: "expected \(expectedChanges) changed row(s), got \(sqlite3_changes(db))"
            )
        }
    }

    private func executeTransactionControl(_ sql: String, operation: String) throws {
        let result = sqlite3_exec(db, sql, nil, nil, nil)
        guard result == SQLITE_OK else {
            throw sqliteOperationError(operation: operation, code: result)
        }
    }

    private func rollbackAfterFailure() {
        guard sqlite3_get_autocommit(db) == 0 else { return }
        let result = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
        if result != SQLITE_OK {
            AppLogger.speakers.error("Transaction ROLLBACK failed", ["sqlite_error": dbErrorMessage()])
        }
    }

    private func sqliteOperationError(operation: String, code: Int32) -> SQLiteOperationError {
        SQLiteOperationError(operation: operation, code: code, detail: dbErrorMessage())
    }

    /// Log and return the sqlite3_errmsg for the current database connection
    func dbErrorMessage() -> String {
        if let db = db {
            return String(cString: sqlite3_errmsg(db))
        }
        return "database not open"
    }

    // MARK: - Speaker Management

    /// SQLITE_TRANSIENT tells SQLite to copy the blob data immediately, preventing dangling pointer issues
    let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    static let isoFormatter = ISO8601DateFormatter()

    /// Add a new speaker or update an existing one's embedding.
    /// When updating, uses exponential moving average to refine the voice fingerprint.
    ///
    /// When `existingId` is non-nil and the DB has no matching row, the caller's
    /// UUID is used for the newly-inserted row instead of minting a fresh one.
    /// Callers that pre-generate IDs (e.g. naming coordinator) rely on this;
    /// callers that pass `nil` always get a fresh UUID.
    public func addOrUpdateSpeaker(embedding: [Float], existingId: UUID? = nil) -> SpeakerProfile {
        return addOrUpdateSpeaker(
            embedding: embedding,
            existingId: existingId,
            blendAlpha: SpeakerWritePathPolicy.confidentBlendAlpha
        )
    }

    /// Gated write-back: `blendAlpha` controls how much of the new embedding is blended into an
    /// existing matched profile's voiceprint. `0` freezes the fingerprint while still bumping
    /// call-count / last-seen (records the appearance without contaminating the identity).
    /// New-speaker inserts ignore `blendAlpha`. See `SpeakerWritePathPolicy`.
    public func addOrUpdateSpeaker(embedding: [Float], existingId: UUID?, blendAlpha: Float) -> SpeakerProfile {
        if isExecutingOnQueue {
            return groupedAddOrUpdateSpeaker(embedding: embedding, existingId: existingId, blendAlpha: blendAlpha)
        }
        return queue.sync {
            groupedAddOrUpdateSpeaker(embedding: embedding, existingId: existingId, blendAlpha: blendAlpha)
        }
    }

    func addOrUpdateSpeakerImpl(embedding: [Float], existingId: UUID?, blendAlpha: Float) -> SpeakerProfile {
        guard isDatabaseOpen else {
            AppLogger.speakers.error("CRITICAL: addOrUpdateSpeaker returning in-memory-only profile — database not open, speaker will NOT be persisted", ["existingId": existingId?.uuidString ?? "new"])
            recordMutationFailure(operation: "add or update speaker", code: SQLITE_MISUSE)
            return SpeakerProfile(id: existingId ?? UUID(), displayName: nil, nameSource: nil, embedding: embedding, firstSeen: Date(), lastSeen: Date(), callCount: 1, confidence: 0.5, disputeCount: 0)
        }

        let now = Self.isoFormatter.string(from: Date())

        if let existingId = existingId, let existing = getSpeakerImpl(id: existingId) {
            guard existing.embedding.count == embedding.count else {
                AppLogger.speakers.warning(
                    "Refusing to blend speaker embeddings with different dimensions",
                    [
                        "id": existingId.uuidString,
                        "existing_dim": "\(existing.embedding.count)",
                        "new_dim": "\(embedding.count)"
                    ]
                )
                return insertSpeakerImpl(embedding: embedding, preferredId: nil, now: now)
            }

            // Update: blend embedding with exponential moving average.
            // alpha is the write-time contamination gate (SpeakerWritePathPolicy): the caller
            // passes a reduced/zero weight for marginal or ambiguous matches so a low-quality
            // re-identification cannot permanently drift a mature profile's stored voiceprint.
            // alpha == 0 leaves the embedding byte-identical while still recording the appearance.
            let alpha = max(0, min(1, blendAlpha))
            let blended = zip(existing.embedding, embedding).map { old, new in
                old * (1 - alpha) + new * alpha
            }
            let normalized = SpeakerVectorMath.l2Normalize(blended)
            let newConfidence = min(1.0, existing.confidence + 0.1)

            var sqlSucceeded = false
            let sql = """
            UPDATE speakers SET embedding = ?, last_seen = ?, call_count = call_count + 1, confidence = ?
            WHERE id = ?;
            """
            var statement: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
                let embeddingData = normalized.withUnsafeBufferPointer { Data(buffer: $0) }
                sqlite3_bind_blob(statement, 1, (embeddingData as NSData).bytes, Int32(embeddingData.count), SQLITE_TRANSIENT)
                sqlite3_bind_text(statement, 2, (now as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(statement, 3, newConfidence)
                sqlite3_bind_text(statement, 4, (existingId.uuidString as NSString).utf8String, -1, SQLITE_TRANSIENT)
                if sqlite3_step(statement) != SQLITE_DONE {
                    AppLogger.speakers.error("Failed to update speaker embedding", ["sqlite_error": dbErrorMessage(), "id": existingId.uuidString])
                    recordMutationFailure(operation: "update speaker embedding", code: sqlite3_errcode(db))
                } else {
                    sqlSucceeded = true
                }
            } else {
                AppLogger.speakers.error("Failed to prepare update speaker", ["sqlite_error": dbErrorMessage()])
                recordMutationFailure(operation: "prepare update speaker", code: sqlite3_errcode(db))
            }
            sqlite3_finalize(statement)

            // The UPDATE did not land, so hand back the profile as stored, never the unsaved blend.
            guard sqlSucceeded else {
                AppLogger.speakers.error("CRITICAL: speaker update was NOT persisted to database — returning the stored profile", ["id": existingId.uuidString])
                return existing
            }
            var updatedExemplars = existing.exemplars
            let inTransaction = isInTransaction
            recordContributionImpl(profileId: existingId, embedding: embedding, kind: SpeakerProvenanceKind.contribution)
            // Multi-exemplar voiceprints: fold this confirmed session mean into the profile's
            // exemplar set so distinct capture conditions (clean in-person vs compressed remote)
            // are stored separately rather than blended into one mediocre average. Gated on
            // alpha > 0 — the same write-back quality gate that protects the average — so an
            // ambiguous/frozen match never seeds or drifts an exemplar either.
            if alpha > 0, !leftTransaction(since: inTransaction) {
                updatedExemplars = updateExemplarsImpl(profileId: existingId, newMean: embedding, average: normalized)
            }

            return SpeakerProfile(
                id: existingId,
                displayName: existing.displayName,
                nameSource: existing.nameSource,
                embedding: normalized,
                firstSeen: existing.firstSeen,
                lastSeen: Date(),
                callCount: existing.callCount + 1,
                confidence: newConfidence,
                disputeCount: existing.disputeCount,
                confirmedMeetingCount: existing.confirmedMeetingCount,
                exemplars: updatedExemplars
            )
        } else {
            return insertSpeakerImpl(embedding: embedding, preferredId: existingId, now: now)
        }
    }

    private func insertSpeakerImpl(embedding: [Float], preferredId: UUID?, now: String) -> SpeakerProfile {
        let newId = preferredId ?? UUID()
        let normalized = SpeakerVectorMath.l2Normalize(embedding)
        let embeddingData = normalized.withUnsafeBufferPointer { Data(buffer: $0) }

        var sqlSucceeded = false
        let sql = """
        INSERT INTO speakers (id, embedding, first_seen, last_seen, call_count, confidence)
        VALUES (?, ?, ?, ?, 1, 0.5);
        """
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
            sqlite3_bind_text(statement, 1, (newId.uuidString as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_blob(statement, 2, (embeddingData as NSData).bytes, Int32(embeddingData.count), SQLITE_TRANSIENT)
            sqlite3_bind_text(statement, 3, (now as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(statement, 4, (now as NSString).utf8String, -1, SQLITE_TRANSIENT)
            if sqlite3_step(statement) != SQLITE_DONE {
                AppLogger.speakers.error("Failed to insert new speaker", ["sqlite_error": dbErrorMessage(), "id": newId.uuidString])
                recordMutationFailure(operation: "insert new speaker", code: sqlite3_errcode(db))
            } else {
                sqlSucceeded = true
            }
        } else {
            AppLogger.speakers.error("Failed to prepare insert speaker", ["sqlite_error": dbErrorMessage()])
            recordMutationFailure(operation: "prepare insert speaker", code: sqlite3_errcode(db))
        }
        sqlite3_finalize(statement)

        if !sqlSucceeded {
            AppLogger.speakers.error("CRITICAL: new speaker was NOT persisted to database — profile exists only in memory", ["id": newId.uuidString])
        } else {
            recordContributionImpl(profileId: newId, embedding: embedding, kind: SpeakerProvenanceKind.seed)
        }

        AppLogger.speakers.info("Created new speaker", ["id": "\(newId)"])
        return SpeakerProfile(
            id: newId,
            displayName: nil,
            nameSource: nil,
            embedding: normalized,
            firstSeen: Date(),
            lastSeen: Date(),
            callCount: 1,
            confidence: 0.5,
            disputeCount: 0
        )
    }

    // MARK: - Row Parsing

    /// Parse a SpeakerProfile from the current row of an open prepared statement.
    /// Column order must match the standard speaker SELECT:
    ///   0=id, 1=display_name, 2=name_source, 3=embedding,
    ///   4=first_seen, 5=last_seen, 6=call_count, 7=confidence,
    ///   8=dispute_count, 9=confirmed_meeting_count
    private func parseSpeakerRow(_ statement: OpaquePointer, isoFormatter: ISO8601DateFormatter) -> SpeakerProfile {
        let idStr = sqlite3_column_text(statement, 0).map(String.init(cString:)) ?? ""
        let displayName: String? = sqlite3_column_text(statement, 1).map { String(cString: $0) }
        let nameSource: String? = sqlite3_column_text(statement, 2).map { String(cString: $0) }

        // Read embedding BLOB
        let blobPtr = sqlite3_column_blob(statement, 3)
        let blobSize = sqlite3_column_bytes(statement, 3)
        var embedding: [Float] = []
        if let ptr = blobPtr, blobSize > 0 {
            let floatCount = Int(blobSize) / MemoryLayout<Float>.size
            embedding = Array(UnsafeBufferPointer(
                start: ptr.assumingMemoryBound(to: Float.self),
                count: floatCount
            ))
        }

        let firstSeenStr = sqlite3_column_text(statement, 4).map(String.init(cString:)) ?? ""
        let lastSeenStr = sqlite3_column_text(statement, 5).map(String.init(cString:)) ?? ""
        let callCount = Int(sqlite3_column_int(statement, 6))
        let confidence = sqlite3_column_double(statement, 7)
        let disputeCount = Int(sqlite3_column_int(statement, 8))
        let confirmedMeetingCount = Int(sqlite3_column_int(statement, 9))

        let parsedId = UUID(uuidString: idStr)
        if parsedId == nil {
            AppLogger.speakers.warning("Corrupt speaker UUID in database, using random UUID", ["raw_id": idStr])
        }
        let firstSeen = Self.parseISO8601Date(firstSeenStr)
        if firstSeen == nil {
            AppLogger.speakers.warning("Corrupt first_seen date in database, using current date", ["raw_date": firstSeenStr, "id": idStr])
        }
        let lastSeen = Self.parseISO8601Date(lastSeenStr)
        if lastSeen == nil {
            AppLogger.speakers.warning("Corrupt last_seen date in database, using current date", ["raw_date": lastSeenStr, "id": idStr])
        }

        return SpeakerProfile(
            id: parsedId ?? UUID(),
            displayName: displayName,
            nameSource: nameSource,
            embedding: embedding,
            firstSeen: firstSeen ?? Date(),
            lastSeen: lastSeen ?? Date(),
            callCount: callCount,
            confidence: confidence,
            disputeCount: disputeCount,
            confirmedMeetingCount: confirmedMeetingCount
        )
    }

    // MARK: - Speaker Queries

    /// Get all stored speakers
    public func allSpeakers() -> [SpeakerProfile] {
        // Safe inside performMutationBatch, which already runs on `queue`.
        if isExecutingOnQueue { return allSpeakersImpl() }
        return queue.sync { allSpeakersImpl() }
    }

    func allSpeakersImpl() -> [SpeakerProfile] {
        guard isDatabaseOpen else {
            AppLogger.speakers.error("allSpeakers called while database is not open")
            return []
        }
        var speakers: [SpeakerProfile] = []
        let sql = """
        SELECT s.id, s.display_name, s.name_source, s.embedding, s.first_seen, s.last_seen,
               s.call_count, s.confidence, s.dispute_count,
               (SELECT COUNT(*) FROM speaker_profile_confirmations c WHERE c.profile_id = s.id)
        FROM speakers s
        ORDER BY s.last_seen DESC;
        """
        var statement: OpaquePointer?

        if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW, let stmt = statement {
                speakers.append(parseSpeakerRow(stmt, isoFormatter: Self.isoFormatter))
            }
        } else {
            AppLogger.speakers.error("Failed to prepare allSpeakers query", ["sqlite_error": dbErrorMessage()])
        }
        sqlite3_finalize(statement)

        // Attach multi-exemplar voiceprints as a read-side cache. One batched query, so the hot
        // pipeline snapshot stays a single pass. Legacy profiles with no exemplar rows keep [].
        let exemplarsByProfile = exemplarsByProfileImpl()
        if !exemplarsByProfile.isEmpty {
            for i in speakers.indices {
                if let exemplars = exemplarsByProfile[speakers[i].id] {
                    speakers[i].exemplars = exemplars
                }
            }
        }
        return speakers
    }

    /// Get a single speaker by ID
    public func getSpeaker(id: UUID) -> SpeakerProfile? {
        // Safe inside performMutationBatch, which already runs on `queue`.
        if isExecutingOnQueue { return getSpeakerImpl(id: id) }
        return queue.sync { getSpeakerImpl(id: id) }
    }

    func getSpeakerImpl(id: UUID) -> SpeakerProfile? {
        guard isDatabaseOpen else { return nil }

        let sql = """
        SELECT s.id, s.display_name, s.name_source, s.embedding, s.first_seen, s.last_seen,
               s.call_count, s.confidence, s.dispute_count,
               (SELECT COUNT(*) FROM speaker_profile_confirmations c WHERE c.profile_id = s.id)
        FROM speakers s
        WHERE s.id = ?;
        """
        var statement: OpaquePointer?
        var profile: SpeakerProfile?

        if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
            sqlite3_bind_text(statement, 1, (id.uuidString as NSString).utf8String, -1, SQLITE_TRANSIENT)
            if sqlite3_step(statement) == SQLITE_ROW, let stmt = statement {
                profile = parseSpeakerRow(stmt, isoFormatter: Self.isoFormatter)
            }
        } else {
            AppLogger.speakers.error("Failed to prepare getSpeaker query", ["sqlite_error": dbErrorMessage(), "id": id.uuidString])
        }
        sqlite3_finalize(statement)
        if profile != nil {
            profile?.exemplars = exemplarEmbeddingsImpl(forProfileId: id)
        }
        return profile
    }

    func speakerExistsImpl(id: UUID) -> Bool {
        guard isDatabaseOpen else { return false }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM speakers WHERE id = ? LIMIT 1;", -1, &statement, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (id.uuidString as NSString).utf8String, -1, SQLITE_TRANSIENT)
        return sqlite3_step(statement) == SQLITE_ROW
    }

    /// Delete a speaker profile
    public func deleteSpeaker(id: UUID) {
        // Matches the isExecutingOnQueue guard every sibling mutator (setDisplayName,
        // restoreProfile, mergeProfiles, ...) already has: without it, calling this from
        // inside performMutationBatch's mutations closure — which runs the closure via
        // queue.sync — deadlocks/traps on a nested queue.sync onto the same serial queue.
        if isExecutingOnQueue {
            deleteSpeakerImpl(id: id)
            return
        }
        queue.sync {
            // One transaction, so a failed speakers DELETE keeps the person's
            // confirmations and exemplars instead of leaving them half-deleted.
            pendingMutationError = nil
            defer { pendingMutationError = nil }
            do {
                try throwingTransaction {
                    deleteSpeakerImpl(id: id)
                    if let pendingMutationError { throw pendingMutationError }
                }
            } catch {
                AppLogger.speakers.error("deleteSpeaker rolled back", ["error": error.localizedDescription, "id": id.uuidString])
            }
        }
    }

    private func deleteSpeakerImpl(id: UUID) {
        guard isDatabaseOpen else {
            AppLogger.speakers.error("deleteSpeaker failed — database not open", ["id": id.uuidString])
            recordMutationFailure(operation: "delete speaker", code: SQLITE_MISUSE)
            return
        }
        // Never touch merge history if this ID is already gone (for example an absorbed
        // alias of a surviving keeper): scrubbing by source_id would wipe the keeper's
        // live undo-merge history.
        guard speakerExistsImpl(id: id) else { return }
        // Collect every profile absorbed into `id` (direct or chained) before scrubbing
        // `speaker_merge_events`, so deleting a merged profile leaves no orphaned
        // snapshots, provenance embeddings, or confirmation-move rows behind.
        let affectedIds = Array(mergedAliasIdsImpl(of: id).union([id]))
        deleteExemplarsImpl(profileId: id)
        deleteNegativeExemplarsImpl(profileId: id)
        deleteConfirmationsImpl(profileId: id)
        deleteProvenanceAndMergeHistoryImpl(forProfileIds: affectedIds)
        let sql = "DELETE FROM speakers WHERE id = ?;"
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
            sqlite3_bind_text(statement, 1, (id.uuidString as NSString).utf8String, -1, SQLITE_TRANSIENT)
            if sqlite3_step(statement) != SQLITE_DONE {
                // Matches every sibling mutator: record the failure so a caller running
                // this inside performMutationBatch gets a thrown error and rolls the whole
                // batch back, instead of the batch committing with the row still present.
                AppLogger.speakers.error("Failed to delete speaker", ["sqlite_error": dbErrorMessage(), "id": id.uuidString])
                recordMutationFailure(operation: "delete speaker", code: sqlite3_errcode(db))
            }
        } else {
            AppLogger.speakers.error("Failed to prepare deleteSpeaker", ["sqlite_error": dbErrorMessage()])
            recordMutationFailure(operation: "prepare delete speaker", code: sqlite3_errcode(db))
        }
        sqlite3_finalize(statement)
    }
}

// MARK: - SpeakerStore conformance
// Empty extension — protocol signatures match SpeakerDatabase's existing methods exactly
// (including methods supplied by extensions in SpeakerEmbeddingMatcher and SpeakerProfileMerger).

extension SpeakerDatabase: SpeakerStore {}
