import MCP
import XCTest
@testable import transcripted_mcp

/// Promise: bad input is refused out loud with the fix in the message, and
/// harmless variants (case, spaces, plurals, numbers as text, null) work.
final class ToolInputValidationTests: SurfaceFixtureTestCase {
    private func resultKinds(_ result: CallTool.Result) -> [String] {
        let object = surfaceJSON(result) as? [String: Any]
        let items = (object?["results"] ?? object?["items"]) as? [[String: Any]] ?? []
        return items.compactMap { $0["kind"] as? String }
    }

    // MARK: Enums

    func testUnknownKindListsTheAllowedValues() {
        for tool in ["search", "recent_context"] {
            var arguments: [String: Value] = ["kind": .string("notes")]
            if tool == "search" { arguments["query"] = .string("pricing") }
            assertInputError(fixture.call(tool, arguments), mentions: ["kind must be one of", "\"meeting\"", "\"dictation\"", "\"writing\"", "\"notes\""])
        }
        XCTAssertEqual(telemetry.observations.map(\.result), ["invalid_input", "invalid_input"])
    }

    func testKindAcceptsCaseSpacesAndPlurals() {
        let result = fixture.call("search", ["query": .string("pricing"), "kind": .string(" Meetings ")])
        XCTAssertNotEqual(result.isError, true, surfaceText(result))
        XCTAssertEqual(Set(resultKinds(result)), ["meeting"])

        let recent = fixture.call("recent_context", ["kind": .string("dictations")])
        XCTAssertEqual(Set(resultKinds(recent)), ["dictation"])
    }

    func testUnknownModeListsTheAllowedValuesAndKeywordMeansLexical() {
        assertInputError(
            fixture.call("search", ["query": .string("pricing"), "mode": .string("fuzzy")]),
            mentions: ["mode must be one of", "\"hybrid\"", "\"lexical\"", "\"semantic\""]
        )
        let keyword = fixture.call("search", ["query": .string("pricing"), "mode": .string("Keyword")])
        XCTAssertNotEqual(keyword.isError, true, surfaceText(keyword))
    }

    func testUnknownSectionIsAnErrorThatPointsAtTheSummaryFields() {
        let summary = fixture.call("read_meeting", ["filename": .string("Call_2026-11-20_10-00-00"), "section": .string("summary")])
        assertInputError(summary, mentions: ["section must be one of", "\"full\"", "\"transcript\"", "\"speakers\"", "summary"])

        assertInputError(
            fixture.call("read_meeting", ["filename": .string("Call_2026-11-20_10-00-00"), "section": .string("bogus")]),
            mentions: ["section must be one of"]
        )

        let speakers = fixture.call("read_meeting", ["filename": .string("Call_2026-11-20_10-00-00"), "section": .string("Speaker")])
        XCTAssertNotEqual(speakers.isError, true)
        XCTAssertTrue(surfaceText(speakers).hasPrefix("---"))
        XCTAssertFalse(surfaceText(speakers).contains("## Full Transcript"))
    }

    // MARK: Numbers

    func testNumbersSentAsTextWork() {
        let list = fixture.call("list_meetings", ["count": .string("1")])
        XCTAssertEqual((surfaceJSON(list) as? [Any])?.count, 1)

        let page = fixture.call("read_dictation", ["filename": .string("Dictations_2026-11-27"), "limit": .string("1")])
        let object = surfaceJSON(page) as? [String: Any]
        XCTAssertEqual(object?["returned"] as? Int, 1)
        XCTAssertEqual(object?["next_offset"] as? Int, 1)
    }

    func testCountBelowOneOrNotANumberIsAnError() {
        assertInputError(fixture.call("list_meetings", ["count": .int(0)]), mentions: ["count must be at least 1", "got 0"])
        assertInputError(fixture.call("search", ["query": .string("pricing"), "count": .int(-1)]), mentions: ["count must be at least 1"])
        assertInputError(fixture.call("recent_context", ["count": .string("ten")]), mentions: ["count must be a whole number", "ten"])
        assertInputError(fixture.call("list_dictations", ["count": .bool(true)]), mentions: ["count must be a whole number"])
        assertInputError(
            fixture.call("read_meeting", ["filename": .string("Call_2026-11-20_10-00-00"), "offset": .int(-5)]),
            mentions: ["offset must be at least 0"]
        )
        assertInputError(
            fixture.call("read_writing", ["filename": .string("Writing_2026-11-26"), "limit": .int(0)]),
            mentions: ["limit must be at least 1"]
        )
    }

    func testCountAboveTheMaximumIsCappedAndTheObjectReplySaysSo() {
        let result = fixture.call("recent_context", ["count": .int(500)])
        let object = surfaceJSON(result) as? [String: Any]
        XCTAssertEqual(object?["notices"] as? [String], ["count 500 is above the maximum of 50, so 50 was used."])

        let page = fixture.call("read_dictation", ["filename": .string("Dictations_2026-11-27"), "limit": .double(1e30)])
        let pageObject = surfaceJSON(page) as? [String: Any]
        XCTAssertEqual((pageObject?["notices"] as? [String])?.count, 1)
        XCTAssertEqual(pageObject?["returned"] as? Int, 2)
    }

    func testNullMeansNotGiven() {
        let result = fixture.call("search", [
            "query": .string("pricing"), "kind": .null, "mode": .null, "count": .null,
            "date_from": .null, "speaker": .null, "made_up": .null,
        ])
        XCTAssertNotEqual(result.isError, true, surfaceText(result))
        XCTAssertFalse(resultKinds(result).isEmpty)
    }

    // MARK: Argument names

    func testUnknownArgumentNamesTheValidOnesAndTheUsualMixUp() {
        assertInputError(
            fixture.call("search", ["query": .string("pricing"), "limit": .int(2)]),
            mentions: ["Unknown argument \"limit\" for search", "count", "Valid arguments: query, kind, mode, speaker, count, date, date_from, date_to."]
        )
        assertInputError(
            fixture.call("list_meetings", ["query": .string("pricing")]),
            mentions: ["Unknown argument \"query\" for list_meetings", "Valid arguments: count, date, date_from, date_to."]
        )
        assertInputError(fixture.call("who_is", ["name": .string("Dana")]), mentions: ["Did you mean \"speaker\"?"])
        assertInputError(fixture.call("read_meeting", ["filename": .string("x"), "count": .int(3)]), mentions: ["Did you mean \"limit\"?"])
        assertInputError(fixture.call("status", ["verbose": .bool(true)]), mentions: ["Unknown argument \"verbose\" for status", "takes no arguments"])
    }

    func testSearchAndRecentContextTakeADateLikeTheListTools() {
        let search = fixture.call("search", ["query": .string("pricing"), "date": .string("yesterday")])
        XCTAssertEqual(resultKinds(search), ["dictation"], surfaceText(search))

        let recent = fixture.call("recent_context", ["date": .string("yesterday")])
        let object = surfaceJSON(recent) as? [String: Any]
        XCTAssertEqual(object?["date_range"] as? [String: String], ["from": "2026-11-27", "to": "2026-11-27"])
        XCTAssertEqual(Set(resultKinds(recent)), ["meeting", "dictation"])
    }

    func testEmptyReplyEchoesTheResolvedRange() {
        let result = fixture.call("list_writing", ["date": .string("last month")])
        XCTAssertNotEqual(result.isError, true)
        let object = surfaceJSON(result) as? [String: Any]
        XCTAssertEqual(object?["date_range"] as? [String: String], ["from": "2026-10-01", "to": "2026-10-31"])
        XCTAssertNotNil(object?["hint"])
    }

    func testBadDatesAreErrorsNotEmptyResults() {
        assertInputError(fixture.call("list_meetings", ["date": .string("2026-13-45")]), mentions: ["date: \"2026-13-45\"", "Today is 2026-11-28"])
        assertInputError(fixture.call("search", ["query": .string("pricing"), "date_from": .string("11/01/2026")]), mentions: ["date_from"])
        assertInputError(
            fixture.call("recent_context", ["date_from": .string("2026-11-27"), "date_to": .string("2026-11-01")]),
            mentions: ["is after date_to"]
        )
        assertInputError(
            fixture.call("list_meetings", ["date": .string("2026-11-27"), "date_from": .string("2026-11-01")]),
            mentions: ["not both"]
        )
    }

    // MARK: Files

    func testTrailingMdIsAccepted() {
        let result = fixture.call("read_meeting", ["filename": .string("Call_2026-11-20_10-00-00.md")])
        XCTAssertNotEqual(result.isError, true)
        XCTAssertTrue(surfaceText(result).contains("pricing tiers"))
    }

    func testMissingMeetingSuggestsRealFilenamesBySameDayOrTitle() {
        let byDay = fixture.call("read_meeting", ["filename": .string("2026-11-27 Meeting")])
        assertInputError(byDay, mentions: ["Meeting not found", "\"Call_2026-11-27_18-30-00\" (Launch plan)"])
        XCTAssertFalse(surfaceText(byDay).contains("Call_2026-11-20"))

        let byTitle = fixture.call("read_meeting", ["filename": .string("Pricing review")])
        assertInputError(byTitle, mentions: ["\"Call_2026-11-20_10-00-00\" (Pricing review with Priya)"])
        XCTAssertEqual(telemetry.observations.last?.result, "empty_not_found")
    }

    func testMissingDayFileSuggestsTheDayAndEntryIdAloneNamesTheFile() {
        assertInputError(
            fixture.call("read_dictation", ["filename": .string("2026-11-27")]),
            mentions: ["Dictation not found", "\"Dictations_2026-11-27\""]
        )
        assertInputError(
            fixture.call("read_dictation", ["entry_id": .string("dictation-20261127-182333-000")]),
            mentions: ["Missing required parameter: filename", "Dictations_2026-11-27"]
        )
        assertInputError(
            fixture.call("read_writing", ["filename": .string("Writing 2026-11-26")]),
            mentions: ["\"Writing_2026-11-26\""]
        )
    }

    // MARK: Old tool names

    func testRemovedSummaryToolsPointAtReadMeeting() {
        for name in ["recap", "digest", "decisions", "list_decisions", "list_action_items", "commitments", "open_questions"] {
            assertInputError(fixture.call(name), mentions: ["\(name) tool was removed", "read_meeting", "search", "action items"])
        }
    }

    func testOtherRemovedToolsSayWhatToUseNow() {
        assertInputError(fixture.call("show_recent_meetings"), mentions: ["removed", "recent_context", "list_meetings"])
        assertInputError(fixture.call("get_live_meeting_context"), mentions: ["removed", "saved captures only"])
        assertInputError(fixture.call("listMeetings"), mentions: ["Unknown tool: listMeetings", "list_meetings, read_meeting"])
    }

    func testSearchMeetingsRoutesToSearchLimitedToMeetings() {
        // "pricing" is in a meeting and in a dictation; the old name only
        // returns meetings, and is counted as a search.
        let result = fixture.call("search_meetings", ["query": .string("pricing")])
        XCTAssertNotEqual(result.isError, true, surfaceText(result))
        XCTAssertEqual(resultKinds(result), ["meeting"])
        XCTAssertEqual(telemetry.observations.last?.toolKind, "search")
        XCTAssertEqual(telemetry.observations.last?.captureKind, "meeting")

        let ranged = fixture.call("search_meetings", ["query": .string("pricing"), "range": .string("2026-11-27..2026-11-28")])
        XCTAssertTrue(resultKinds(ranged).isEmpty)
        XCTAssertNotEqual(ranged.isError, true)
    }

    func testSearchContextAliasStillWorks() {
        let result = fixture.call("search_context", ["query": .string("launch")])
        XCTAssertNotEqual(result.isError, true)
        XCTAssertFalse(resultKinds(result).isEmpty)
    }
}
