import MCP
import XCTest
@testable import transcripted_mcp

/// Promise: a date written as midnight means that day, in any zone; a weekday
/// name means the most recent such day, today included; and a day file with
/// no entries shows a `datetime` on its own `date`. The clock is injected:
/// Saturday 2026-11-28 at 11:00 in Chicago.
final class DateArgumentEdgeTests: SurfaceFixtureTestCase {
    private func resolve(_ expression: String) -> DayRange? {
        DateExpression.resolve(expression, time: fixture.time)
    }

    private func day(_ value: String) -> DayRange {
        DayRange(start: value, end: value)
    }

    // MARK: Midnight

    func testMidnightInAnyZoneIsTheDayAsWritten() {
        for value in [
            "2026-11-27T00:00:00Z", "2026-11-27T00:00:00.000Z", "2026-11-27T00:00:00,0z",
            "2026-11-27T00:00Z", "2026-11-27T00:00:00+05:30", "2026-11-27 00:00:00-08:00",
            "2026-11-27T00:00:00+0000", "2026-11-27T00:00:00",
        ] {
            XCTAssertEqual(resolve(value), day("2026-11-27"), value)
        }
    }

    func testAnyOtherTimeStillUsesItsLocalDay() {
        // One second past midnight UTC is still the evening before in Chicago.
        XCTAssertEqual(resolve("2026-11-27T00:00:01Z"), day("2026-11-26"))
        XCTAssertEqual(resolve("2026-11-27T00:00:00.5Z"), day("2026-11-26"))
        XCTAssertEqual(resolve("2026-11-28T03:00:00Z"), day("2026-11-27"))
        XCTAssertEqual(resolve("2026-11-27T23:30:00-06:00"), day("2026-11-27"))
    }

    func testAMidnightDateToKeepsThatDay() {
        let reply = surfaceJSON(fixture.call("recent_context", [
            "kind": .string("meeting"), "date_from": .string("2026-11-27T00:00:00Z"), "date_to": .string("2026-11-27T00:00:00Z"),
        ])) as? [String: Any]
        XCTAssertEqual(reply?["date_range"] as? [String: String], ["from": "2026-11-27", "to": "2026-11-27"])
        let filenames = (reply?["items"] as? [[String: Any]])?.compactMap { $0["filename"] as? String }
        XCTAssertEqual(filenames, ["Call_2026-11-27_18-30-00"], "the Nov 27 meeting is not dropped")

        let date = surfaceJSON(fixture.call("search", ["query": .string("pricing"), "date": .string("2026-11-27T00:00:00Z")])) as? [String: Any]
        XCTAssertEqual(date?["date_range"] as? [String: String], ["from": "2026-11-27", "to": "2026-11-27"])
    }

    // MARK: Weekdays

    func testAWeekdayIsTheMostRecentSuchDayTodayIncluded() {
        let table: [(String, String)] = [
            ("saturday", "2026-11-28"), ("Sat", "2026-11-28"),
            ("friday", "2026-11-27"), ("FRI", "2026-11-27"),
            ("thursday", "2026-11-26"), ("thu", "2026-11-26"),
            ("wednesday", "2026-11-25"), ("Wed", "2026-11-25"),
            ("tuesday", "2026-11-24"), ("tue", "2026-11-24"),
            ("Monday", "2026-11-23"), ("mon", "2026-11-23"),
            ("sunday", "2026-11-22"), (" Sun ", "2026-11-22"),
        ]
        for (expression, expected) in table {
            XCTAssertEqual(resolve(expression), day(expected), expression)
        }
        XCTAssertNil(resolve("next monday"))
        XCTAssertNil(resolve("mondays"))
    }

    func testSinceMondayWorksAsTheRecentContextDescriptionSays() {
        let reply = surfaceJSON(fixture.call("recent_context", ["date_from": .string("Monday")])) as? [String: Any]
        XCTAssertEqual(reply?["date_range"] as? [String: String], ["from": "2026-11-23"])
        let days = Set((reply?["items"] as? [[String: Any]] ?? []).compactMap { $0["date"] as? String })
        XCTAssertEqual(days, ["2026-11-27", "2026-11-26"], "the Nov 20 meeting is before Monday")
    }

    func testTheUnknownDateErrorListsWeekdays() {
        let result = fixture.call("list_meetings", ["date": .string("someday")])
        assertInputError(result, mentions: ["weekday name such as Monday", "Today is 2026-11-28"])
    }

    // MARK: Empty day files

    func testAnEmptyDayShowsADatetimeOnItsOwnDate() throws {
        try writeFixture(
            makeDictationDayJSON(date: "2026-11-25", markdownFilename: "Dictations_2026-11-25.md", entries: []),
            filename: "Dictations_2026-11-25",
            to: fixture.dictationsDir
        )
        try writeFixture(makeWritingDayMarkdown(date: "2026-11-25", entries: []), filename: "Writing_2026-11-25", to: fixture.writingDir)
        try fixture.index.reconcile(
            meetingDirs: [fixture.meetingsDir], dictationDirs: [fixture.dictationsDir], writingDirs: [fixture.writingDir]
        )

        for tool in ["list_dictations", "list_writing"] {
            let days = surfaceJSON(fixture.call(tool, ["date": .string("2026-11-25")])) as? [[String: Any]] ?? []
            let empty = days.first { ($0["entry_count"] as? Int) == 0 }
            XCTAssertNotNil(empty, "\(tool): \(days)")
            XCTAssertEqual(empty?["date"] as? String, "2026-11-25", tool)
            XCTAssertEqual(empty?["datetime"] as? String, "2026-11-25T00:00:00-06:00", tool)
        }

        // A day with entries keeps the time of its latest entry.
        let busy = (surfaceJSON(fixture.call("list_dictations", ["date": .string("2026-11-27")])) as? [[String: Any]])?.first
        XCTAssertEqual(busy?["datetime"] as? String, "2026-11-27T18:23:33-06:00")
    }
}
