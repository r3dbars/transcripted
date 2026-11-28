import MCP
import XCTest
@testable import transcripted_mcp

/// Promise: every timestamp in a JSON reply is local ISO 8601 with a numeric
/// offset, `date` stays the local day, raw Markdown replies are untouched, and
/// `status` says what "now" is.
final class TimestampReplyTests: SurfaceFixtureTestCase {
    private static let timestampKeys: Set<String> = [
        "datetime", "created_at", "now", "newest_meeting", "newest_dictation", "newest_writing",
    ]
    private static let localWithOffset = try! NSRegularExpression(
        pattern: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+-]\d{2}:\d{2}$"#
    )

    /// Every timestamp-named string anywhere in a JSON value.
    private func timestamps(in value: Any?) -> [String] {
        if let object = value as? [String: Any] {
            return object.flatMap { key, child -> [String] in
                if Self.timestampKeys.contains(key), let text = child as? String { return [text] }
                return timestamps(in: child)
            }
        }
        if let array = value as? [Any] { return array.flatMap { timestamps(in: $0) } }
        return []
    }

    private func assertAllCarryAnOffset(_ result: CallTool.Result, expectAtLeast minimum: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNotEqual(result.isError, true, surfaceText(result), file: file, line: line)
        let found = timestamps(in: surfaceJSON(result))
        XCTAssertGreaterThanOrEqual(found.count, minimum, surfaceText(result), file: file, line: line)
        for value in found {
            let range = NSRange(value.startIndex..., in: value)
            XCTAssertNotNil(Self.localWithOffset.firstMatch(in: value, range: range), "no offset: \(value)", file: file, line: line)
        }
    }

    func testEveryJSONReplyUsesLocalTimeWithAnOffset() {
        assertAllCarryAnOffset(fixture.call("list_meetings"), expectAtLeast: 2)
        assertAllCarryAnOffset(fixture.call("list_dictations"), expectAtLeast: 1)
        assertAllCarryAnOffset(fixture.call("list_writing"), expectAtLeast: 1)
        assertAllCarryAnOffset(fixture.call("recent_context", ["count": .int(50)]), expectAtLeast: 5)
        assertAllCarryAnOffset(fixture.call("read_dictation", ["filename": .string("Dictations_2026-11-27"), "limit": .int(5)]), expectAtLeast: 2)
        assertAllCarryAnOffset(fixture.call("read_writing", ["filename": .string("Writing_2026-11-26"), "offset": .int(0), "limit": .int(5)]), expectAtLeast: 1)
        assertAllCarryAnOffset(fixture.call("read_meeting", ["filename": .string("Call_2026-11-20_10-00-00"), "limit": .int(1)]), expectAtLeast: 1)
        assertAllCarryAnOffset(fixture.call("status"), expectAtLeast: 4)
    }

    func testAnEveningDictationKeepsItsLocalDayAndLocalTime() {
        // 6:23 PM on Nov 27 in Chicago is stored as 00:23 UTC on Nov 28.
        let result = fixture.call("recent_context", ["kind": .string("dictation"), "count": .int(1)])
        let item = ((surfaceJSON(result) as? [String: Any])?["items"] as? [[String: Any]])?.first
        XCTAssertEqual(item?["date"] as? String, "2026-11-27")
        XCTAssertEqual(item?["datetime"] as? String, "2026-11-27T18:23:33-06:00")
    }

    func testMeetingWallClockGetsTheLocalOffset() {
        let result = fixture.call("list_meetings", ["count": .int(1)])
        let item = (surfaceJSON(result) as? [[String: Any]])?.first
        XCTAssertEqual(item?["date"] as? String, "2026-11-27")
        XCTAssertEqual(item?["datetime"] as? String, "2026-11-27T18:30:00-06:00")
    }

    func testEntryReadShowsItsCaptureTimeLocally() {
        let result = fixture.call("read_dictation", [
            "filename": .string("Dictations_2026-11-27"),
            "entry_id": .string("dictation-20261127-182333-000"),
        ])
        XCTAssertTrue(surfaceText(result).contains("Captured: 2026-11-27T18:23:33-06:00"), surfaceText(result))
    }

    func testSmallRawMarkdownReadsStayByteIdentical() throws {
        let url = fixture.dictationsDir.appendingPathComponent("Dictations_2026-11-27.md")
        let onDisk = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(surfaceText(fixture.call("read_dictation", ["filename": .string("Dictations_2026-11-27")])), onDisk)
    }

    func testStatusSaysNowTodayZoneFreshnessAndSemanticState() throws {
        let result = fixture.call("status")
        let payload = try JSONDecoder().decode(StatusResult.self, from: Data(surfaceText(result).utf8))
        XCTAssertEqual(payload.now, "2026-11-28T11:00:00-06:00")
        XCTAssertEqual(payload.timeZone, "America/Chicago")
        XCTAssertEqual(payload.today, "2026-11-28")
        XCTAssertEqual(payload.newestMeeting, "2026-11-27T18:30:00-06:00")
        XCTAssertEqual(payload.newestDictation, "2026-11-27T18:23:33-06:00")
        XCTAssertEqual(payload.newestWriting, "2026-11-26T09:42:11-06:00")
        // The fixture index has no embedding backend.
        XCTAssertEqual(payload.semanticSearch, "unavailable")
    }

    func testSemanticStateIsLoadingUntilStartupFinishes() throws {
        let dir = makeTempDir()
        defer { removeTempDir(dir) }
        let index = try TranscriptIndex(indexDir: dir, embeddingProvider: AlwaysAvailableEmbeddingProvider())
        XCTAssertEqual(semanticSearchState(index: index, startupRunning: false), .loading, "no pass has validated the model yet")
        index.reconcileEmbeddings()
        XCTAssertEqual(semanticSearchState(index: index, startupRunning: true), .loading)
        XCTAssertEqual(semanticSearchState(index: index, startupRunning: false), .ready)
    }
}

private struct AlwaysAvailableEmbeddingProvider: EmbeddingProvider {
    let modelID = "surface-test.v1"
    let dimension = 2
    var isAvailable: Bool { true }

    func embed(_ text: String) -> [Float]? { [1, 0] }
}
