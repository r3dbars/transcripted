import Foundation
import SQLite3

// MARK: - Newest capture per kind (for `status`)

struct NewestCaptures: Equatable {
    /// Stored timestamps, before conversion to local time.
    let meeting: String?
    let dictation: String?
    let writing: String?
}

extension TranscriptIndex {
    /// The newest stored timestamp of each kind. Meetings store local wall
    /// clock and dictation/writing store UTC, each in one consistent text
    /// format per kind, so a text MAX within one kind is the newest.
    func newestCaptures() throws -> NewestCaptures {
        try queue.sync {
            NewestCaptures(
                meeting: try scalarText("SELECT MAX(datetime) FROM meetings"),
                dictation: try scalarText("SELECT MAX(created_at) FROM dictation_entries"),
                writing: try scalarText("SELECT MAX(created_at) FROM writing_entries")
            )
        }
    }

    /// Single-value text query. Must run inside `queue.sync`.
    private func scalarText(_ sql: String) throws -> String? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MCPIndexError.queryFailed(dbError())
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return colTextOptional(stmt, 0)
    }
}
