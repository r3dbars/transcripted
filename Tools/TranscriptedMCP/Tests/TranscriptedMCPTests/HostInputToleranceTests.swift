import MCP
import XCTest
@testable import transcripted_mcp

/// Promise: what hosts and models routinely send does not fail a call. An
/// empty string means "not given", keys a host adds on its own are ignored,
/// `limit` means `count` on the tools that take a count, and the input errors
/// that remain say what to send instead.
final class HostInputToleranceTests: SurfaceFixtureTestCase {
    private func object(_ result: CallTool.Result, file: StaticString = #filePath, line: UInt = #line) -> [String: Any] {
        XCTAssertNotEqual(result.isError, true, surfaceText(result), file: file, line: line)
        return (surfaceJSON(result) as? [String: Any]) ?? [:]
    }

    private func items(_ result: CallTool.Result) -> [[String: Any]] {
        if let array = surfaceJSON(result) as? [[String: Any]] { return array }
        let reply = (surfaceJSON(result) as? [String: Any]) ?? [:]
        return ((reply["results"] ?? reply["items"]) as? [[String: Any]]) ?? []
    }

    // MARK: Empty strings

    func testEmptyStringsMeanNotGivenOnEveryOptionalArgument() {
        let blank: Value = .string("")
        let spaces: Value = .string("   ")
        let search = object(fixture.call("search", [
            "query": .string("pricing"), "kind": blank, "mode": spaces, "count": blank,
            "speaker": blank, "date": spaces, "date_from": blank, "date_to": blank,
        ]))
        XCTAssertFalse(items(fixture.call("search", ["query": .string("pricing"), "kind": blank])).isEmpty)
        XCTAssertNil(search["date_range"], "a blank date is no date filter")
        XCTAssertEqual(Set((search["results"] as? [[String: Any]] ?? []).compactMap { $0["kind"] as? String }), ["meeting", "dictation"])

        let recent = object(fixture.call("recent_context", ["kind": blank, "count": spaces, "date_from": blank]))
        XCTAssertEqual((recent["items"] as? [Any])?.count, 5, "every item, with the default count")

        let meetings = fixture.call("list_meetings", ["count": blank, "date": blank, "date_from": blank, "date_to": blank])
        XCTAssertEqual(items(meetings).count, 2)

        let read = fixture.call("read_meeting", ["filename": .string("Call_2026-11-20_10-00-00"), "section": blank, "offset": blank, "limit": blank])
        XCTAssertNotEqual(read.isError, true, surfaceText(read))
        XCTAssertTrue(surfaceText(read).contains("pricing tiers"), "a blank section is the full file")

        let entry = fixture.call("read_dictation", ["filename": .string("Dictations_2026-11-27"), "entry_id": blank])
        XCTAssertTrue(surfaceText(entry).contains("Book the dentist"), "a blank entry_id reads the whole day")
    }

    func testABlankRequiredArgumentIsStillMissing() {
        assertInputError(fixture.call("search", ["query": .string("  ")]), mentions: ["Missing required parameter: query"])
        assertInputError(fixture.call("who_is", ["speaker": .string("")]), mentions: ["Missing required parameter: speaker"])
    }

    // MARK: Keys a host adds

    func testHostAddedKeysAreIgnored() {
        let meta: Value = .object(["progressToken": .string("t-1")])
        XCTAssertEqual(items(fixture.call("list_meetings", ["count": .int(1), "_meta": meta])).count, 1)
        XCTAssertFalse(items(fixture.call("search", ["query": .string("pricing"), "_trace": .string("x"), "random_string": .string("x")])).isEmpty)
        XCTAssertNotEqual(fixture.call("who_is", ["speaker": .string("Priya"), "random_string": .string("dummy")]).isError, true)
    }

    func testStatusIgnoresWhateverItIsSent() {
        for arguments: [String: Value] in [["random_string": .string("x")], ["verbose": .bool(true)], ["_meta": .object([:])]] {
            let status = object(fixture.call("status", arguments))
            XCTAssertEqual(status["today"] as? String, "2026-11-28")
        }
    }

    // MARK: limit as count

    func testLimitIsAnotherNameForCountOnSearchAndTheListTools() {
        XCTAssertEqual(items(fixture.call("search", ["query": .string("pricing"), "limit": .int(1)])).count, 1)
        XCTAssertEqual(items(fixture.call("search_meetings", ["query": .string("launch"), "limit": .string("1")])).count, 1)
        XCTAssertEqual(items(fixture.call("recent_context", ["limit": .int(2)])).count, 2)
        XCTAssertEqual(items(fixture.call("list_meetings", ["limit": .int(1)])).count, 1)
        XCTAssertEqual(items(fixture.call("list_dictations", ["limit": .int(1)])).count, 1)
        XCTAssertEqual(items(fixture.call("list_writing", ["limit": .int(1)])).count, 1)
        XCTAssertEqual(items(fixture.call("recent_context", ["limit": .int(2), "count": .string("2")])).count, 2, "the same value twice is fine")
    }

    func testLimitAndCountThatDisagreeAreAnError() {
        assertInputError(
            fixture.call("search", ["query": .string("pricing"), "limit": .int(2), "count": .int(5)]),
            mentions: ["count or limit, not both", "count 5", "limit 2", "Send just count"]
        )
    }

    func testALimitStandingInForCountIsNamedInItsErrors() {
        assertInputError(fixture.call("list_meetings", ["limit": .int(0)]), mentions: ["limit must be at least 1", "from 1 to 50"])
    }

    func testReadToolsKeepTheirOwnLimit() {
        let page = object(fixture.call("read_writing", ["filename": .string("Writing_2026-11-26"), "limit": .int(1)]))
        XCTAssertEqual(page["returned"] as? Int, 1)
        assertInputError(fixture.call("read_meeting", ["filename": .string("Call_2026-11-20_10-00-00"), "count": .int(3)]), mentions: ["Did you mean \"limit\"?"])
    }

    // MARK: Other input errors

    func testKindSentAsAListNamesTheAllowedValues() {
        assertInputError(
            fixture.call("search", ["query": .string("pricing"), "kind": .array([.string("meeting"), .string("dictation")])]),
            mentions: ["kind takes one value", "\"all\"", "\"meeting\"", "\"dictation\"", "\"writing\"", "a list"]
        )
        XCTAssertEqual(telemetry.observations.last?.result, "invalid_input")
    }

    func testAnOverlongSpeakerIsAClearInputError() {
        let long = String(repeating: "a", count: 1_000_000)
        for tool in ["search", "who_is"] {
            var arguments: [String: Value] = ["speaker": .string(long)]
            if tool == "search" { arguments["query"] = .string("pricing") }
            assertInputError(fixture.call(tool, arguments), mentions: ["speaker is too long", "at most 200", "the person's name"])
            XCTAssertEqual(telemetry.observations.last?.result, "invalid_input", tool)
        }
        let limit = String(repeating: "b", count: 200)
        XCTAssertNotEqual(fixture.call("search", ["query": .string("pricing"), "speaker": .string(limit)]).isError, true)
        assertInputError(fixture.call("search", ["query": .string("pricing"), "speaker": .string(limit + "b")]), mentions: ["201 characters"])
    }

    func testStrictInputErrorsSayWhatToSendInstead() {
        assertInputError(fixture.call("search", ["query": .string("pricing"), "count": .int(0)]), mentions: ["count must be at least 1", "Send a whole number from 1 to 50", "default of 10"])
        assertInputError(fixture.call("recent_context", ["count": .string("ten")]), mentions: ["Send a whole number from 1 to 50"])
        assertInputError(
            fixture.call("read_dictation", ["filename": .string("Dictations_2026-11-27"), "offset": .int(-1)]),
            mentions: ["offset must be at least 0", "Send 0", "next_offset"]
        )
        assertInputError(
            fixture.call("read_meeting", ["filename": .string("Call_2026-11-20_10-00-00"), "limit": .int(0)]),
            mentions: ["limit must be at least 1", "from 1 to 1000", "leave it out"]
        )
        assertInputError(
            fixture.call("search", ["query": .string("pricing"), "date": .string("today"), "date_to": .string("today")]),
            mentions: ["not both", "send only date", "drop date"]
        )
    }

    // MARK: Wrong read tool

    func testADayFileGivenToTheWrongReadToolPointsAtTheRightOne() {
        let dictation = fixture.call("read_meeting", ["filename": .string("Dictations_2026-11-27")])
        assertInputError(dictation, mentions: ["dictation day file", "read_dictation", "{\"filename\":\"Dictations_2026-11-27\"}"])
        XCTAssertFalse(surfaceText(dictation).contains("Call_2026-11-27"), "no same-day meeting is offered instead")

        assertInputError(fixture.call("read_meeting", ["filename": .string("Writing_2026-11-26.md")]), mentions: ["read_writing", "\"Writing_2026-11-26\""])
        assertInputError(fixture.call("read_writing", ["filename": .string("Dictations_2026-11-27")]), mentions: ["read_dictation"])
        assertInputError(fixture.call("read_dictation", ["filename": .string("writing_2026-11-26")]), mentions: ["read_writing", "\"Writing_2026-11-26\""])
    }

    func testAMeetingGivenToADayReadToolPointsAtReadMeeting() {
        assertInputError(
            fixture.call("read_dictation", ["filename": .string("Call_2026-11-20_10-00-00")]),
            mentions: ["is a meeting", "read_meeting {\"filename\":\"Call_2026-11-20_10-00-00\"}"]
        )
        assertInputError(fixture.call("read_writing", ["filename": .string("Call_2026-11-27_18-30-00.md")]), mentions: ["read_meeting"])
        // A bare day is not a meeting name: it still gets the same-day day file.
        assertInputError(fixture.call("read_dictation", ["filename": .string("2026-11-27")]), mentions: ["Dictation not found", "\"Dictations_2026-11-27\""])
    }

    // MARK: JSON text

    func testSlashesInRepliesAreNotEscaped() {
        let status = surfaceText(fixture.call("status"))
        XCTAssertTrue(status.contains("\"America/Chicago\""), status)
        XCTAssertFalse(status.contains("\\/"), status)

        let empty = surfaceText(fixture.call("search", ["query": .string("kubernetes")]))
        XCTAssertTrue(empty.contains("searched_directories"), empty)
        XCTAssertFalse(empty.contains("\\/"), empty)
    }
}
