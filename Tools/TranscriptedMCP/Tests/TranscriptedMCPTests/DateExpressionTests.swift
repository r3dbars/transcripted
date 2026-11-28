import MCP
import XCTest
@testable import transcripted_mcp

/// Promise: date arguments accept a day, an ISO date-time, or a plain
/// expression, resolved in the user's zone against an injected clock; anything
/// else is refused with the accepted forms and today's date.
final class DateExpressionTests: XCTestCase {
    private let chicago = TimeZone(identifier: "America/Chicago")!

    private func instant(_ iso: String) -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: iso)!
    }

    private func time(_ iso: String) -> MCPTimeContext {
        MCPTimeContext(now: instant(iso), timeZone: chicago)
    }

    private func resolve(_ expression: String, at iso: String) -> DayRange? {
        DateExpression.resolve(expression, time: time(iso))
    }

    func testExpressionTableOnASaturdayMorning() {
        // Saturday 2026-11-28, 11:00 in Chicago.
        let now = "2026-11-28T11:00:00-06:00"
        let table: [(String, DayRange)] = [
            ("2026-11-09", DayRange(start: "2026-11-09", end: "2026-11-09")),
            ("today", DayRange(start: "2026-11-28", end: "2026-11-28")),
            ("yesterday", DayRange(start: "2026-11-27", end: "2026-11-27")),
            ("3 days ago", DayRange(start: "2026-11-25", end: "2026-11-25")),
            ("1 day ago", DayRange(start: "2026-11-27", end: "2026-11-27")),
            ("last 7 days", DayRange(start: "2026-11-22", end: "2026-11-28")),
            ("last 1 day", DayRange(start: "2026-11-28", end: "2026-11-28")),
            ("this week", DayRange(start: "2026-11-23", end: "2026-11-29")),
            ("last week", DayRange(start: "2026-11-16", end: "2026-11-22")),
            ("this month", DayRange(start: "2026-11-01", end: "2026-11-30")),
            ("last month", DayRange(start: "2026-10-01", end: "2026-10-31")),
        ]
        for (expression, expected) in table {
            XCTAssertEqual(resolve(expression, at: now), expected, expression)
        }
    }

    func testHarmlessSpellingVariantsResolve() {
        let now = "2026-11-28T11:00:00-06:00"
        XCTAssertEqual(resolve("  Last_Week ", at: now), DayRange(start: "2026-11-16", end: "2026-11-22"))
        XCTAssertEqual(resolve("TODAY", at: now), DayRange(start: "2026-11-28", end: "2026-11-28"))
        XCTAssertEqual(resolve("past 2 days", at: now), DayRange(start: "2026-11-27", end: "2026-11-28"))
    }

    func testWeeksRunMondayToSunday() {
        // Late Sunday evening locally is already Monday in UTC: still the
        // week that ends today.
        XCTAssertEqual(resolve("this week", at: "2026-11-29T23:30:00-06:00"), DayRange(start: "2026-11-23", end: "2026-11-29"))
        XCTAssertEqual(resolve("today", at: "2026-11-29T23:30:00-06:00"), DayRange(start: "2026-11-29", end: "2026-11-29"))
        // Just after midnight on Monday a new week starts.
        XCTAssertEqual(resolve("this week", at: "2026-11-30T00:15:00-06:00"), DayRange(start: "2026-11-30", end: "2026-12-06"))
        XCTAssertEqual(resolve("last week", at: "2026-11-30T00:15:00-06:00"), DayRange(start: "2026-11-23", end: "2026-11-29"))
    }

    func testLastMonthCrossesTheYear() {
        XCTAssertEqual(resolve("last month", at: "2026-01-05T09:00:00-06:00"), DayRange(start: "2025-12-01", end: "2025-12-31"))
    }

    func testISODateTimeUsesItsLocalDay() {
        let now = "2026-11-28T11:00:00-06:00"
        // A zone-less date-time keeps its own day, so the day is not dropped.
        XCTAssertEqual(resolve("2026-11-09T23:59:59", at: now), DayRange(start: "2026-11-09", end: "2026-11-09"))
        XCTAssertEqual(resolve("2026-11-09T00:00:00", at: now), DayRange(start: "2026-11-09", end: "2026-11-09"))
        // 03:00 UTC on the 28th is 9 PM on the 27th in Chicago.
        XCTAssertEqual(resolve("2026-11-28T03:00:00Z", at: now), DayRange(start: "2026-11-27", end: "2026-11-27"))
    }

    func testUnknownFormsDoNotResolve() {
        let now = "2026-11-28T11:00:00-06:00"
        for bad in ["11/27/2026", "2026-13-45", "2026-02-30", "yesterday-ish", "", "next week", "last week please"] {
            XCTAssertNil(resolve(bad, at: now), bad)
        }
    }

    // MARK: Arguments built from expressions

    private func filter(_ arguments: [String: Value], tool: String = "list_meetings") throws -> DateFilter {
        let params = CallTool.Parameters(name: tool, arguments: arguments)
        return try ToolArguments(params).dateFilter(time: time("2026-11-28T11:00:00-06:00"))
    }

    func testDateTakesTheWholeRangeAndFromToTakeTheirEnds() throws {
        XCTAssertEqual(try filter(["date": .string("last week")]), DateFilter(from: "2026-11-16", to: "2026-11-22"))
        XCTAssertEqual(try filter(["date_from": .string("last week")]), DateFilter(from: "2026-11-16", to: nil))
        XCTAssertEqual(try filter(["date_to": .string("last week")]), DateFilter(from: nil, to: "2026-11-22"))
        XCTAssertEqual(try filter(["date_from": .null, "date_to": .null]), DateFilter.none)
        XCTAssertEqual(try filter(["date": .string("yesterday")]).echo, ResolvedDateRange(from: "2026-11-27", to: "2026-11-27"))
    }

    func testUnknownDateNamesTheArgumentTodayAndTheAcceptedForms() {
        XCTAssertThrowsError(try filter(["date_from": .string("11/01/2026")], tool: "search")) { error in
            let message = (error as? ToolInputError)?.message ?? ""
            XCTAssertTrue(message.hasPrefix("date_from: \"11/01/2026\""), message)
            XCTAssertTrue(message.contains("Today is 2026-11-28 (America/Chicago)"), message)
            XCTAssertTrue(message.contains("YYYY-MM-DD"), message)
            XCTAssertTrue(message.contains("last week"), message)
        }
    }

    func testReversedRangeIsAnError() {
        XCTAssertThrowsError(try filter(["date_from": .string("2026-11-27"), "date_to": .string("2026-11-01")])) { error in
            let message = (error as? ToolInputError)?.message ?? ""
            XCTAssertTrue(message.contains("date_from (2026-11-27) is after date_to (2026-11-01)"), message)
        }
    }

    func testDateWithFromOrToIsAnError() {
        XCTAssertThrowsError(try filter(["date": .string("2026-11-27"), "date_from": .string("2026-11-01")])) { error in
            let message = (error as? ToolInputError)?.message ?? ""
            XCTAssertTrue(message.contains("not both"), message)
        }
    }
}
