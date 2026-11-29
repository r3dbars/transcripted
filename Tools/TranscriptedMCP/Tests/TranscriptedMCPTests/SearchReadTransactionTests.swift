import SQLite3
import XCTest
@testable import transcripted_mcp

/// Promise: one search reads one consistent snapshot of the index and always
/// lets go of it, also when the search fails, so the next reindex is never
/// blocked by a search that went wrong.
final class SearchReadTransactionTests: WordSearchFixtureCase {
    private func execute(_ sql: String) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(indexDir.appendingPathComponent("mcp_index.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
    }

    func testAFailedSearchLeavesTheIndexFreeForTheNextReindex() throws {
        try writeDictations(["Marcus booked the lighthouse tour"])
        let index = try makeIndex()

        // Another process breaks a table mid-life: the search fails.
        try execute("ALTER TABLE writing_entries_fts RENAME TO writing_entries_fts_away")
        XCTAssertThrowsError(try search(index, "lighthouse"))
        try execute("ALTER TABLE writing_entries_fts_away RENAME TO writing_entries_fts")

        // The failed search must not still hold a transaction.
        try writeDictations(["Priya moved the ferry booking"], date: "2026-04-08")
        XCTAssertNoThrow(try index.reconcile(meetingDirs: [captureDir], dictationDirs: [captureDir], writingDirs: [captureDir]))
        XCTAssertEqual(identities(try search(index, "ferry")), [dictationID(0, date: "2026-04-08")])
        XCTAssertEqual(identities(try search(index, "lighthouse")), [dictationID(0)])
    }

    func testRepeatedSearchesNeverBlockAReindex() throws {
        try writeDictations(["Marcus booked the lighthouse tour"])
        let index = try makeIndex()
        for _ in 0..<5 {
            _ = try search(index, "lighthouse tour")
        }

        try writeDictations(["Priya moved the ferry booking"], date: "2026-04-08")
        XCTAssertNoThrow(try index.reconcile(meetingDirs: [captureDir], dictationDirs: [captureDir], writingDirs: [captureDir]))
        XCTAssertEqual(identities(try search(index, "ferry")), [dictationID(0, date: "2026-04-08")])
    }
}
