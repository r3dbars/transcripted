import Foundation
import SQLite3

// MARK: - Folders reconcile couldn't open
//
// A capture folder that can't be opened (an ejected drive, a lost
// permission) is not an empty one. Reconcile keeps the rows of its kind
// until the folder can be read again.

extension TranscriptIndex {
    /// Indexed filenames of every kind with a folder that couldn't be opened
    /// this pass. Must run on `queue`.
    func filenamesOfUnreadableKinds(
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
}
