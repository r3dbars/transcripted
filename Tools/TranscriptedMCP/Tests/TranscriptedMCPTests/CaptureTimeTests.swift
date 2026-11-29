import XCTest
@testable import transcripted_mcp

/// Promise: every stored capture time comes out as local ISO 8601 with a
/// numeric offset, whatever convention it was stored in.
final class CaptureTimeTests: XCTestCase {
    private let chicago = TimeZone(identifier: "America/Chicago")!

    private func local(_ stored: String, in zone: TimeZone? = nil) -> String {
        CaptureTime.localTimestamp(stored, in: zone ?? chicago)
    }

    func testUTCEveningEntryLandsOnTheLocalDayBefore() {
        // 6:23 PM on Nov 27 in Chicago is already Nov 28 in UTC.
        XCTAssertEqual(local("2026-11-28T00:23:33.460Z"), "2026-11-27T18:23:33-06:00")
        XCTAssertEqual(local("2026-11-28T05:59:59Z"), "2026-11-27T23:59:59-06:00")
        XCTAssertEqual(local("2026-11-28T06:00:00Z"), "2026-11-28T00:00:00-06:00")
    }

    func testWrittenOffsetsInEitherSpellingAreRespected() {
        XCTAssertEqual(local("2026-04-07T09:15:00-0500"), "2026-04-07T09:15:00-05:00")
        XCTAssertEqual(local("2026-04-07T14:15:00+0000"), "2026-04-07T09:15:00-05:00")
        XCTAssertEqual(local("2026-04-07T16:15:00+02:00"), "2026-04-07T09:15:00-05:00")
    }

    func testZonelessMeetingTimeKeepsItsDigitsAndGetsTheLocalOffset() {
        XCTAssertEqual(local("2026-11-27T10:02:19"), "2026-11-27T10:02:19-06:00")
        XCTAssertEqual(local("2026-07-04T10:02:19"), "2026-07-04T10:02:19-05:00")
        XCTAssertEqual(local("2026-07-04T10:02"), "2026-07-04T10:02:00-05:00")
    }

    func testDaylightSavingEdges() {
        // Fall back: 1:30 AM happens twice; the earlier (daylight) offset wins.
        XCTAssertEqual(local("2026-11-01T01:30:00"), "2026-11-01T01:30:00-05:00")
        // Spring forward: 2:30 AM never shows on the clock; keep the digits
        // with the offset in effect before the jump (the same instant as 3:30 CDT).
        XCTAssertEqual(local("2026-03-08T02:30:00"), "2026-03-08T02:30:00-06:00")
        XCTAssertEqual(local("2026-03-08T03:30:00"), "2026-03-08T03:30:00-05:00")
    }

    func testUTCZoneUsesANumericOffset() {
        let utc = TimeZone(identifier: "UTC")!
        XCTAssertEqual(local("2026-11-28T00:23:33Z", in: utc), "2026-11-28T00:23:33+00:00")
        let kolkata = TimeZone(identifier: "Asia/Kolkata")!
        XCTAssertEqual(local("2026-11-28T00:23:33Z", in: kolkata), "2026-11-28T05:53:33+05:30")
    }

    func testValuesThatAreNotDateTimesPassThrough() {
        XCTAssertEqual(local("2026-11-27"), "2026-11-27")
        XCTAssertEqual(local("not a time"), "not a time")
        XCTAssertEqual(local(""), "")
    }

    func testTimeContextReportsTodayAndNowInTheInjectedZone() {
        let now = ISO8601DateFormatter().date(from: "2026-11-28T03:10:00Z")!
        let time = MCPTimeContext(now: now, timeZone: chicago)
        XCTAssertEqual(time.today, "2026-11-27")
        XCTAssertEqual(time.nowString, "2026-11-27T21:10:00-06:00")
    }

    func testLocalizeTimestampsRewritesEachElement() {
        struct Row { var datetime: String }
        var rows = [Row(datetime: "2026-11-28T00:23:33Z"), Row(datetime: "2026-11-27T10:02:19")]
        MCPTimeContext(now: Date(timeIntervalSince1970: 0), timeZone: chicago).localizeTimestamps(in: &rows, at: \.datetime)
        XCTAssertEqual(rows.map(\.datetime), ["2026-11-27T18:23:33-06:00", "2026-11-27T10:02:19-06:00"])
    }
}
