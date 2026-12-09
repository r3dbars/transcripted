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
    func groupedWrite<T>(_ body: () -> T) -> T {
        guard let db, sqlite3_get_autocommit(db) != 0,
              sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            return body()
        }
        let result = body()
        // A statement error that already ended the transaction (SQLite rolls
        // back on I/O or disk-full errors) was logged by that statement.
        guard sqlite3_get_autocommit(db) == 0 else { return result }
        if sqlite3_exec(db, "COMMIT", nil, nil, nil) != SQLITE_OK {
            AppLogger.speakers.error("Speaker write COMMIT failed", ["sqlite_error": dbErrorMessage()])
            recordMutationFailure(operation: "commit speaker write", code: sqlite3_errcode(db))
            if sqlite3_get_autocommit(db) == 0 {
                sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            }
        }
        return result
    }
}
