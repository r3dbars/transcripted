import XCTest
@testable import TranscriptedCaptureKit

final class CaptureMarkdownParserTests: XCTestCase {
    func testParseDictationDayEntriesSortedByCreatedAt() throws {
        let markdown = """
        ---
        title: "Dictations for 2026-04-07"
        date: 2026-04-07
        capture_type: dictation_day
        format_version: 1
        ---

        # Dictations for 2026-04-07

        ## 6:30 PM - Evening note

        Entry ID: `dictation-2`
        Captured: 2026-04-07T18:30:00Z
        Source app: Mail
        Delivery: pasted
        Words: 7

        Remember to send the recap before dinner

        ## 9:15 AM - Morning note

        Entry ID: `dictation-1`
        Captured: 2026-04-07T09:15:00Z
        Source app: Slack
        Bundle ID: `com.example.slack`
        Delivery: copied
        Words: 7

        Ship the follow-up note to product today
        """

        let url = URL(fileURLWithPath: "/tmp/Dictations_2026-04-07.md")
        let parsed = try XCTUnwrap(CaptureMarkdownParser.parseDictationDay(from: markdown, markdownURL: url))

        XCTAssertEqual(parsed.captureType, "dictation_day")
        XCTAssertEqual(parsed.date, "2026-04-07")
        XCTAssertEqual(parsed.formatVersion, 1)
        XCTAssertEqual(parsed.markdownFilename, "Dictations_2026-04-07.md")
        XCTAssertEqual(parsed.entryCount, 2)
        XCTAssertEqual(parsed.entries.map(\.id), ["dictation-1", "dictation-2"])
        XCTAssertEqual(parsed.entries.first?.title, "Morning note")
        XCTAssertEqual(parsed.entries.first?.sourceAppBundleId, "com.example.slack")
        XCTAssertEqual(parsed.wordCount, 14)
    }
}
