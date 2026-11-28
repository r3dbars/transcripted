import MCP
import XCTest
@testable import transcripted_mcp

/// Promise: the `search` reply follows the same rules as every other tool.
/// Its times are local with an offset, it echoes the date filter it resolved,
/// it says when it adjusted an argument, and what it reports about meaning
/// search agrees with `status`.
final class SearchReplySurfaceTests: SurfaceFixtureTestCase {
    private func object(_ result: CallTool.Result, file: StaticString = #filePath, line: UInt = #line) -> [String: Any] {
        XCTAssertNotEqual(result.isError, true, surfaceText(result), file: file, line: line)
        return (surfaceJSON(result) as? [String: Any]) ?? [:]
    }

    private func results(_ reply: [String: Any]) -> [[String: Any]] {
        (reply["results"] as? [[String: Any]]) ?? []
    }

    func testSearchTimesAreLocalWithAnOffset() {
        // 6:23 PM on Nov 27 in Chicago is stored as 00:23 UTC on Nov 28.
        let dictation = results(object(fixture.call("search", ["query": .string("dentist")]))).first
        XCTAssertEqual(dictation?["kind"] as? String, "dictation")
        XCTAssertEqual(dictation?["date"] as? String, "2026-11-27")
        XCTAssertEqual(dictation?["datetime"] as? String, "2026-11-27T18:23:33-06:00")

        // A meeting stores local wall clock with no zone; it gains the offset.
        let meeting = results(object(fixture.call("search", ["query": .string("landing page"), "kind": .string("meeting")]))).first
        XCTAssertEqual(meeting?["datetime"] as? String, "2026-11-27T18:30:00-06:00")
    }

    func testSearchEchoesTheDateRangeItResolved() {
        // The fixture clock is Saturday 2026-11-28, so last week is Nov 16 to Nov 22.
        let reply = object(fixture.call("search", ["query": .string("pricing"), "date": .string("last week")]))
        let range = reply["date_range"] as? [String: Any]
        XCTAssertEqual(range?["from"] as? String, "2026-11-16")
        XCTAssertEqual(range?["to"] as? String, "2026-11-22")

        let dates = Set(results(reply).compactMap { $0["date"] as? String })
        XCTAssertEqual(dates, ["2026-11-20"], "only the Nov 20 meeting falls in that week")
    }

    func testSearchWithoutADateFilterHasNoDateRange() {
        let reply = object(fixture.call("search", ["query": .string("pricing")]))
        XCTAssertNil(reply["date_range"])
        XCTAssertNil(reply["notices"])
    }

    func testAnEmptySearchStillSaysWhichDaysItLookedAt() {
        let reply = object(fixture.call("search", ["query": .string("kubernetes"), "date_from": .string("yesterday")]))
        XCTAssertTrue(results(reply).isEmpty)
        XCTAssertEqual(reply["match_quality"] as? String, "none")
        XCTAssertEqual((reply["date_range"] as? [String: Any])?["from"] as? String, "2026-11-27")
        XCTAssertNotNil(reply["hint"])
        XCTAssertNotNil(reply["searched_directories"])
    }

    func testACappedCountIsReported() {
        let reply = object(fixture.call("search", ["query": .string("pricing"), "count": .int(500)]))
        let notices = (reply["notices"] as? [String]) ?? []
        XCTAssertEqual(notices.count, 1, surfaceText(fixture.call("search", ["query": .string("pricing"), "count": .int(500)])))
        XCTAssertFalse(results(reply).isEmpty)
    }

    func testSearchAndStatusAgreeWhenThereIsNoMeaningIndex() {
        // The fixture index has no embedding backend.
        let status = object(fixture.call("status"))
        XCTAssertEqual(status["semantic_search"] as? String, "unavailable")

        let reply = object(fixture.call("search", ["query": .string("pricing")]))
        XCTAssertEqual(reply["semantic_ready"] as? Bool, false)
        XCTAssertEqual(reply["mode_used"] as? String, "lexical", "hybrid was asked for, word matching is what ran")
        XCTAssertFalse(results(reply).isEmpty, "word matches do not depend on the meaning index")
    }

    func testTheOldMeetingSearchNameReturnsTheSameReplyShape() {
        let reply = object(fixture.call("search_meetings", ["query": .string("pricing")]))
        XCTAssertNotNil(reply["match_quality"])
        let kinds = Set(results(reply).compactMap { $0["kind"] as? String })
        XCTAssertEqual(kinds, ["meeting"])
    }
}
