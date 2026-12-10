import MCP
import XCTest
@testable import transcripted_mcp

final class ToolHandlersTests: XCTestCase {
    var tempDir: URL!
    private var telemetry: RecordingAgentCaptureQueryTelemetry!

    override func setUp() {
        super.setUp()
        tempDir = makeTempDir()
        telemetry = RecordingAgentCaptureQueryTelemetry()
        AgentCaptureQueryTelemetryRuntime.recorder = telemetry
        // A standalone helper with no saved build info, whatever is installed
        // on this Mac.
        let emptyAppSupport = tempDir!
        AgentCaptureQueryTelemetryRuntime.buildIdentity = {
            .resolve(environment: [:], bundleInfo: nil, appSupportDirectory: emptyAppSupport)
        }
    }

    override func tearDown() {
        AgentCaptureQueryTelemetryRuntime.recorder = AgentCaptureQueryTelemetry.shared
        AgentCaptureQueryTelemetryRuntime.buildIdentity = { .resolve() }
        telemetry = nil
        removeTempDir(tempDir)
        super.tearDown()
    }

    func testReadMeetingSmallFullReadStaysByteIdenticalRawMarkdown() throws {
        let content = makeFixtureJSON(title: "Roadmap Sync", date: "2026-03-26T16:04:11-0500")
        try writeFixture(content, filename: "Call_2026-03-26_16-04-11", to: tempDir)

        let result = try readMeeting(["filename": .string("Call_2026-03-26_16-04-11")])

        XCTAssertNotEqual(result.isError, true)
        XCTAssertEqual(try resultText(result), content)
        let observation = try XCTUnwrap(telemetry.observations.last)
        XCTAssertEqual(observation.toolKind, "read")
        XCTAssertEqual(observation.captureKind, "meeting")
        XCTAssertEqual(observation.sourceCountBucket, "1")
        XCTAssertEqual(observation.resultCountBucket, "2_3")
    }

    func testReadMeetingWindowedFullAndTranscriptSections() throws {
        let utterances = makeSequentialUtterances(count: 6) { "Utterance number \($0)" }
        try writeFixture(
            makeFixtureJSON(title: "Roadmap Sync", date: "2026-03-26T16:04:11-0500", utterances: utterances),
            filename: "Call_2026-03-26_16-04-11",
            to: tempDir
        )

        let full = try readMeeting([
            "filename": .string("Call_2026-03-26_16-04-11"),
            "offset": .int(2),
            "limit": .int(2),
        ])
        XCTAssertNotEqual(full.isError, true)
        let page = try JSONDecoder().decode(MeetingTranscriptPage.self, from: Data(resultText(full).utf8))
        XCTAssertEqual(page.totalUtterances, 6)
        XCTAssertEqual(page.offset, 2)
        XCTAssertEqual(page.returned, 2)
        XCTAssertTrue(page.truncated)
        XCTAssertEqual(page.nextOffset, 4)
        XCTAssertEqual(page.utterances.map(\.text), ["Utterance number 2", "Utterance number 3"])
        XCTAssertTrue(try XCTUnwrap(page.frontmatter).contains("title: \"Roadmap Sync\""))
        XCTAssertTrue(page.hint.contains("offset=4"))
        XCTAssertEqual(telemetry.observations.last?.resultCountBucket, "2_3")

        let transcript = try readMeeting([
            "filename": .string("Call_2026-03-26_16-04-11"),
            "section": .string("transcript"),
            "limit": .int(3),
        ])
        let transcriptPage = try JSONDecoder().decode(
            MeetingTranscriptPage.self,
            from: Data(resultText(transcript).utf8)
        )
        XCTAssertNil(transcriptPage.frontmatter)
        XCTAssertEqual(transcriptPage.offset, 0)
        XCTAssertEqual(transcriptPage.returned, 3)
        XCTAssertEqual(transcriptPage.nextOffset, 3)
        XCTAssertEqual(telemetry.observations.last?.toolKind, "read")
    }

    func testReadMeetingOversizedTranscriptAutoTruncatesWithNextOffset() throws {
        let filler = String(repeating: "budget planning detail ", count: 14)
        let utterances = makeSequentialUtterances(count: 200) { "Utterance \($0): \(filler)" }
        try writeFixture(
            makeFixtureJSON(date: "2026-03-26T16:04:11-0500", utterances: utterances),
            filename: "Call_2026-03-26_16-04-11",
            to: tempDir
        )

        // No offset/limit: the size guard alone must trigger pagination.
        let result = try readMeeting(["filename": .string("Call_2026-03-26_16-04-11")])

        XCTAssertNotEqual(result.isError, true)
        let page = try JSONDecoder().decode(MeetingTranscriptPage.self, from: Data(resultText(result).utf8))
        XCTAssertEqual(page.totalUtterances, 200)
        XCTAssertTrue(page.truncated)
        XCTAssertGreaterThan(page.returned, 0)
        XCTAssertLessThan(page.returned, 200)
        let nextOffset = try XCTUnwrap(page.nextOffset)
        XCTAssertEqual(nextOffset, page.returned)
        XCTAssertTrue(page.hint.contains("offset=\(nextOffset)"))
    }

    private func readMeeting(_ arguments: [String: Value]) throws -> CallTool.Result {
        try handleReadMeeting(
            params: CallTool.Parameters(name: "read_meeting", arguments: arguments),
            meetingDirs: [tempDir]
        )
    }

    private func resultText(_ result: CallTool.Result) throws -> String {
        guard case .text(let text, _, _) = try XCTUnwrap(result.content.first) else {
            XCTFail("Expected text content")
            return ""
        }
        return text
    }
}

private final class RecordingAgentCaptureQueryTelemetry: AgentCaptureQueryTelemetryRecording {
    private(set) var observations: [AgentCaptureQueryObservation] = []

    func track(_ observation: AgentCaptureQueryObservation) {
        observations.append(observation)
    }
}
