import XCTest
@testable import TranscriptedCore

/// Byte-identical formatting coverage for `DateFormattingHelper`'s consolidated
/// formatters (audit 2026-07-08, W1-A5). Pins TimeZone/Locale so these assertions
/// are deterministic regardless of the machine running them.
@available(macOS 14.0, *)
final class DateFormattingHelperTests: XCTestCase {

    /// 2024-01-15 14:30:45.123 UTC
    private let fixedDate = Date(timeIntervalSince1970: 1_705_329_045.123)

    private var originalTimeZone: TimeZone!

    override func setUp() {
        super.setUp()
        originalTimeZone = NSTimeZone.default
        NSTimeZone.default = TimeZone(identifier: "UTC")!
    }

    override func tearDown() {
        NSTimeZone.default = originalTimeZone
        super.tearDown()
    }

    func testFormatDayStampProducesYYYYMMDD() {
        XCTAssertEqual(DateFormattingHelper.formatDayStamp(fixedDate), "2024-01-15")
    }

    func testTranscriptTimestampHoursDoNotChangeGeneralDurationFormatting() {
        XCTAssertEqual(DateFormattingHelper.formatTranscriptTimestamp(3599.999), "59:59")
        XCTAssertEqual(DateFormattingHelper.formatTranscriptTimestamp(3600.999), "01:00:00")
        XCTAssertEqual(DateFormattingHelper.formatTranscriptTimestamp(86400), "24:00:00")
        XCTAssertEqual(DateFormattingHelper.formatTranscriptTimestamp(360000), "100:00:00")
        XCTAssertEqual(DateFormattingHelper.formatDuration(3600), "60:00")
    }

    /// Day files and frontmatter times follow the Mac's time zone as it is
    /// now, not as it was at launch: after travel, a late take lands in the
    /// local day's file.
    func testDayStampAndTimeOfDayFollowASystemTimeZoneChangeAfterFirstUse() {
        let originalTZ = ProcessInfo.processInfo.environment["TZ"]
        defer {
            if let originalTZ { setenv("TZ", originalTZ, 1) } else { unsetenv("TZ") }
            NSTimeZone.resetSystemTimeZone()
        }
        // 2026-12-10 00:30 in London is still 19:30 on Dec 9 in New York.
        let lateTake = Date(timeIntervalSince1970: 1_796_862_600)
        setSystemTimeZone("America/New_York")
        XCTAssertEqual(DateFormattingHelper.formatDayStamp(lateTake), "2026-12-09")
        XCTAssertEqual(DateFormattingHelper.formatTimeOfDay(lateTake), "19:30:00")

        // The traveller lands in London without relaunching the app.
        setSystemTimeZone("Europe/London")
        XCTAssertEqual(DateFormattingHelper.formatDayStamp(lateTake), "2026-12-10")
        XCTAssertEqual(DateFormattingHelper.formatTimeOfDay(lateTake), "00:30:00")
    }

    private func setSystemTimeZone(_ identifier: String) {
        setenv("TZ", identifier, 1)
        NSTimeZone.resetSystemTimeZone()
    }

    func testParseDayStampRoundTripsWithFormat() {
        let parsed = DateFormattingHelper.parseDayStamp("2024-01-15")
        XCTAssertEqual(parsed.map(DateFormattingHelper.formatDayStamp), "2024-01-15")
    }

    func testParseDayStampRejectsMalformedInput() {
        XCTAssertNil(DateFormattingHelper.parseDayStamp("not-a-date"))
    }

    func testFormatISO8601WithoutFractionalSeconds() {
        XCTAssertEqual(DateFormattingHelper.formatISO8601(fixedDate), "2024-01-15T14:30:45Z")
    }

    func testFormatISO8601WithFractionalSeconds() {
        XCTAssertEqual(
            DateFormattingHelper.formatISO8601WithFractionalSeconds(fixedDate),
            "2024-01-15T14:30:45.123Z"
        )
    }

    func testFormatDisplayUsesMediumDateShortTime() {
        // en_US_POSIX doesn't localize dateStyle/timeStyle the way a real locale
        // does, so this asserts against the system's current locale/timezone
        // formatting a fixed reference date, matching how the shared helper is
        // actually consumed by call sites (no explicit locale override).
        let expected: String = {
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            return formatter.string(from: fixedDate)
        }()
        XCTAssertEqual(DateFormattingHelper.formatDisplay(fixedDate), expected)
    }
}
