import XCTest
@testable import transcripted_mcp

/// A search snippet's time is written the way the transcript writes it, so an
/// agent can find that line in `read_meeting` output.
final class TranscriptTimestampTests: XCTestCase {
    func testFormatMatchesTranscriptLineTimes() {
        XCTAssertEqual(TranscriptTimestamp.format(0), "00:00")
        XCTAssertEqual(TranscriptTimestamp.format(65.9), "01:05")
        XCTAssertEqual(TranscriptTimestamp.format(3599), "59:59")
        XCTAssertEqual(TranscriptTimestamp.format(3600), "01:00:00")
        XCTAssertEqual(TranscriptTimestamp.format(3903), "01:05:03")
        XCTAssertEqual(TranscriptTimestamp.format(360_000), "100:00:00")
        XCTAssertEqual(TranscriptTimestamp.format(-.infinity), "00:00")
        XCTAssertEqual(TranscriptTimestamp.format(.nan), "00:00")
    }

    func testSearchSnippetTimeAppearsInTheMeetingTranscript() throws {
        let root = makeTempDir()
        defer { removeTempDir(root) }
        let filename = "Call_2026-03-29_10-00-00"
        try writeFixture(
            makeFixtureJSON(
                durationSeconds: 4_000,
                utterances: [
                    ("mic_0", 0.0, 5.0, "Good morning everyone"),
                    ("system_0", 3903.0, 3910.0, "The glaze order ships on Friday"),
                ]
            ),
            filename: filename,
            to: root
        )
        let index = try TranscriptIndex(indexDir: root)
        try index.reconcile(meetingsDir: root, dictationsDir: root)

        let results = try index.searchUtterances(query: "glaze order", speaker: nil, dateFrom: nil, dateTo: nil)
        let snippet = try XCTUnwrap(results.results.first?.snippets.first)
        XCTAssertEqual(snippet.timestamp, "01:05:03")
        let markdown = try String(contentsOf: root.appendingPathComponent("\(filename).md"), encoding: .utf8)
        XCTAssertTrue(markdown.contains("[\(snippet.timestamp)]"), "the snippet time names a real transcript line")
    }
}
