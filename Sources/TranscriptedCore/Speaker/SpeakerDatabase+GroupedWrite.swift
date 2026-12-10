import Foundation
import SQLite3

extension SpeakerDatabase {
    /// Runs one logical write (a profile update plus its provenance and
    /// exemplar rows) as a single WAL commit instead of one commit per
    /// statement. Only when no transaction is already open: inside a caller's
    /// transaction or batch the statements simply join it. The statements, the
    /// values they write and their per-statement error handling are unchanged;
    /// if `BEGIN` fails they run in autocommit exactly as before. `IMMEDIATE`
    /// takes the write lock up front, under the busy timeout, so a read then
    /// write inside the group can't hit a busy-snapshot error that the
    /// timeout never retries. Call on `queue`.
    ///
    /// `rolledBack` is true when the group's own transaction ended without
    /// committing (a failed `COMMIT`, or a statement error that made SQLite
    /// roll back), so the value `body` built may describe writes that are not
    /// on disk. The caller should re-read what was stored.
    func groupedWrite<T>(_ body: () -> T) -> (value: T, rolledBack: Bool) {
        guard let db, sqlite3_get_autocommit(db) != 0,
              sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            return (body(), false)
        }
        let result = body()
        // A statement error that already ended the transaction (SQLite rolls
        // back on I/O or disk-full errors) was logged by that statement.
        guard sqlite3_get_autocommit(db) == 0 else { return (result, true) }
        if sqlite3_exec(db, "COMMIT", nil, nil, nil) != SQLITE_OK {
            AppLogger.speakers.error("Speaker write COMMIT failed", ["sqlite_error": dbErrorMessage()])
            recordMutationFailure(operation: "commit speaker write", code: sqlite3_errcode(db))
            if sqlite3_get_autocommit(db) == 0 {
                sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            }
            return (result, true)
        }
        return (result, false)
    }

    /// Runs the body of an open transaction with every commit refused. Inside a
    /// live transaction nothing commits anyway, so this changes nothing on the
    /// normal path. But if a statement error makes SQLite end the transaction
    /// (disk-full, I/O, a `RAISE(ROLLBACK)`), the connection drops to
    /// autocommit and each later statement of the unit would commit on its
    /// own. With the hook in place those commits turn into rollbacks, and the
    /// unit's own `COMMIT` then fails, so it lands whole or not at all. The
    /// hook is gone before the caller's `COMMIT`. Call on `queue`.
    ///
    /// Reentrant: after the outer transaction has been rolled back, a nested
    /// write (a merge inside the batch) sees autocommit and opens its own
    /// transaction. Only the outermost scope installs and removes the hook, so
    /// that nested `COMMIT` is refused too instead of landing on its own.
    func refusingStrayCommits(_ body: () throws -> Void) rethrows {
        guard let db else { return try body() }
        if strayCommitGuardDepth == 0 {
            sqlite3_commit_hook(db, { _ in 1 }, nil)
        }
        strayCommitGuardDepth += 1
        defer {
            strayCommitGuardDepth -= 1
            if strayCommitGuardDepth == 0 {
                sqlite3_commit_hook(db, nil, nil)
            }
        }
        try body()
    }

    /// Whether a transaction is open on the connection. Call on `queue`.
    var isInTransaction: Bool {
        db.map { sqlite3_get_autocommit($0) == 0 } ?? false
    }

    /// True when a transaction that was open has since been ended by SQLite
    /// (a statement error such as disk-full or a constraint `RAISE(ROLLBACK)`
    /// rolls the whole transaction back). The connection is then in
    /// autocommit, so any later statement of the same logical write would
    /// commit on its own; callers stop the write instead. Call on `queue`.
    func leftTransaction(since wasInTransaction: Bool) -> Bool {
        wasInTransaction && !isInTransaction
    }

    /// If the grouped write rolled back, none of it is on disk, so hand back
    /// the stored profile instead of the one built for the lost write. A new
    /// speaker that never landed has no stored row and keeps the in-memory
    /// profile, as a failed insert always did. Call on `queue`.
    func groupedAddOrUpdateSpeaker(embedding: [Float], existingId: UUID?, blendAlpha: Float) -> SpeakerProfile {
        let write = groupedWrite { addOrUpdateSpeakerImpl(embedding: embedding, existingId: existingId, blendAlpha: blendAlpha) }
        guard write.rolledBack else { return write.value }
        AppLogger.speakers.error("Speaker write rolled back, returning the stored profile", ["id": write.value.id.uuidString])
        return getSpeakerImpl(id: write.value.id) ?? write.value
    }
}
