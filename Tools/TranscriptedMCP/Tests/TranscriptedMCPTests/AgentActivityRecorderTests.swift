import Foundation
import MCP
import TranscriptedCaptureKit
import XCTest
@testable import transcripted_mcp

final class AgentActivityRecorderTests: XCTestCase {
    private var root: URL!
    private var logURL: URL!
    private var directories: TranscriptedDataDirectories!
    private var index: TranscriptIndex!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcp-activity-test-\(UUID().uuidString)", isDirectory: true)
        let meetings = root.appendingPathComponent("meetings", isDirectory: true)
        let dictations = root.appendingPathComponent("dictations", isDirectory: true)
        let writing = root.appendingPathComponent("writing", isDirectory: true)
        let indexDir = root.appendingPathComponent("index", isDirectory: true)
        let support = root.appendingPathComponent("support", isDirectory: true)
        for dir in [meetings, dictations, writing, indexDir, support] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try """
        ---
        title: "Q4 Pricing Sync"
        date: 2026-11-30
        time: 10:00:00
        duration: "10m 0s"
        speakers:
          - id: spk_0
            name: "Sarah"
        ---

        ## Full Transcript

        [00:05] [System/Sarah] Two prospects balked at the annual seat pricing tier.
        """.write(to: meetings.appendingPathComponent("2026-11-30_Q4-Pricing-Sync.md"), atomically: true, encoding: .utf8)
        try """
        ---
        capture_type: dictation_day
        date: 2026-11-30
        ---

        ## 10:30 AM — Pricing note
        <!-- dictation_id: d1 | created_at: 2026-11-30T16:30:00Z | app: Notes | delivery: pasted -->

        Follow up on annual pricing tier before Friday.
        """.write(to: dictations.appendingPathComponent("Dictations_2026-11-30.md"), atomically: true, encoding: .utf8)

        directories = TranscriptedDataDirectories(
            meetingDirs: [meetings],
            dictationDirs: [dictations],
            writingDirs: [writing],
            indexDir: indexDir
        )
        index = try TranscriptIndex(indexDir: indexDir)
        try index.reconcile(meetingDirs: [meetings], dictationDirs: [dictations], writingDirs: [writing])
        logURL = AgentActivityLog.fileURL(supportRoot: support)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func call(
        _ tool: String,
        _ arguments: [String: Value],
        recorder: AgentActivityRecording
    ) -> CallTool.Result {
        let result = dispatchToolCall(
            params: CallTool.Parameters(name: tool, arguments: arguments),
            index: index,
            directories: directories,
            time: .live(),
            activity: recorder
        )
        recorder.flush()
        return result
    }

    private func makeRecorder(client: String? = "claude-code") -> AgentActivityRecorder {
        let recorder = AgentActivityRecorder(fileURL: logURL)
        recorder.setClient(name: client)
        return recorder
    }

    // MARK: - What a call writes

    func testSearchRecordsClientQueryAndTheCapturesReturned() throws {
        _ = call("search", ["query": .string("annual pricing")], recorder: makeRecorder())
        let entry = try XCTUnwrap(AgentActivityLog.read(from: logURL).first)
        XCTAssertEqual(entry.tool, "search")
        XCTAssertEqual(entry.client, "claude-code")
        XCTAssertEqual(entry.summary, "annual pricing")
        XCTAssertFalse(entry.failed)
        let names = Set(entry.captures.map { "\($0.kind):\($0.name)" })
        XCTAssertEqual(names, ["meeting:Q4 Pricing Sync"])
        XCTAssertEqual(entry.resultCount, 1)
    }

    func testMixedRepliesNameMeetingsByTitleAndDayFilesByFilenameOnce() {
        let reply = """
        {"results":[
          {"kind":"meeting","filename":"2026-11-30_Q4-Pricing-Sync","title":"Q4 Pricing Sync","snippets":[]},
          {"kind":"dictation","filename":"Dictations_2026-11-30","title":"Text derived from what I said","entry_id":"d1"},
          {"kind":"dictation","filename":"Dictations_2026-11-30","title":"Another entry","entry_id":"d2"},
          {"kind":"writing","filename":"Writing_2026-11-29.md","title":"Slack draft"}
        ]}
        """
        let references = AgentActivityEntryBuilder.references(inReply: reply, tool: "search", arguments: [:])
        XCTAssertEqual(references.map(\.kind), ["meeting", "dictation", "writing"])
        XCTAssertEqual(references.map(\.name), ["Q4 Pricing Sync", "Dictations_2026-11-30", "Writing_2026-11-29"])
    }

    func testARepliesPlainTextIsNotMistakenForCaptures() {
        XCTAssertEqual(
            AgentActivityEntryBuilder.references(inReply: "No meetings matched.", tool: "list_meetings", arguments: [:]),
            []
        )
        XCTAssertEqual(
            AgentActivityEntryBuilder.references(inReply: "{ not json", tool: "search", arguments: [:]),
            []
        )
    }

    func testReadMeetingRecordsTheTitleItReturned() throws {
        _ = call("read_meeting", ["filename": .string("2026-11-30_Q4-Pricing-Sync.md")], recorder: makeRecorder())
        let entry = try XCTUnwrap(AgentActivityLog.read(from: logURL).first)
        XCTAssertEqual(entry.tool, "read_meeting")
        XCTAssertEqual(entry.summary, "2026-11-30_Q4-Pricing-Sync")
        XCTAssertEqual(entry.captures, [.init(kind: "meeting", name: "Q4 Pricing Sync")])
        XCTAssertEqual(entry.resultCount, 1)
    }

    func testListAndStatusCallsAreRecordedAndStatusHasNoCount() throws {
        let recorder = makeRecorder()
        _ = call("list_meetings", ["date": .string("2026-11-30")], recorder: recorder)
        _ = call("status", [:], recorder: recorder)
        let entries = AgentActivityLog.read(from: logURL)
        XCTAssertEqual(entries.map(\.tool), ["status", "list_meetings"])
        XCTAssertNil(entries[0].resultCount)
        XCTAssertEqual(entries[1].summary, "2026-11-30")
        XCTAssertEqual(entries[1].captures.map(\.name), ["Q4 Pricing Sync"])
    }

    func testAFailedReadIsMarkedFailedAndNamesNoCapture() throws {
        let result = call("read_meeting", ["filename": .string("nope")], recorder: makeRecorder())
        XCTAssertEqual(result.isError, true)
        let entry = try XCTUnwrap(AgentActivityLog.read(from: logURL).first)
        XCTAssertTrue(entry.failed)
        XCTAssertEqual(entry.captures, [])
        XCTAssertNil(entry.resultCount)
    }

    func testDictionaryWordsAreCountedNeverWritten() throws {
        let words: Value = .array([
            .object(["term": .string("Qwertyuiop")]),
            .object(["term": .string("Zxcvbnm")]),
        ])
        _ = call("add_dictionary_words", ["words": words], recorder: makeRecorder())
        let entry = try XCTUnwrap(AgentActivityLog.read(from: logURL).first)
        XCTAssertEqual(entry.tool, "add_dictionary_words")
        XCTAssertEqual(entry.summary, "2 words")
        let raw = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertFalse(raw.contains("Qwertyuiop"))
        XCTAssertFalse(raw.contains("Zxcvbnm"))
    }

    func testOldAliasesLogUnderTheirCurrentNameAndUnknownToolsAreNotLogged() throws {
        let recorder = makeRecorder()
        _ = call("search_context", ["query": .string("pricing")], recorder: recorder)
        _ = call("not_a_tool", [:], recorder: recorder)
        _ = call("search_meetings", ["query": .string("pricing")], recorder: recorder)
        XCTAssertEqual(AgentActivityLog.read(from: logURL).map(\.tool), ["search", "search"])
    }

    // MARK: - Where it writes, and when it doesn't

    func testDispatchWritesNothingWithoutARecorder() throws {
        _ = dispatchToolCall(
            params: CallTool.Parameters(name: "search", arguments: ["query": .string("pricing")]),
            index: index,
            directories: directories,
            time: .live()
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: logURL.path))
    }

    func testTheSwitchForInternalQueriesTurnsTheLogOff() throws {
        let support = logURL.deletingLastPathComponent()
        let off = AgentActivityRecorder.live(
            supportRoot: support,
            environment: [AgentActivityRecorder.disableEnvironmentKey: "1"]
        )
        XCTAssertTrue(off is NoAgentActivityRecorder)
        let on = AgentActivityRecorder.live(supportRoot: support, environment: [:])
        XCTAssertTrue(on is AgentActivityRecorder)
        _ = call("status", [:], recorder: off)
        XCTAssertFalse(FileManager.default.fileExists(atPath: logURL.path))
    }

    func testTheClientNameCanArriveAfterTheRecorderStarts() throws {
        let recorder = makeRecorder(client: nil)
        _ = call("status", [:], recorder: recorder)
        recorder.setClient(name: "cursor-vscode")
        _ = call("status", [:], recorder: recorder)
        XCTAssertEqual(AgentActivityLog.read(from: logURL).map(\.client), ["cursor-vscode", nil])
    }

    func testTheReplyDoesNotWaitForTheLogWrite() throws {
        let gate = DispatchSemaphore(value: 0)
        let queue = DispatchQueue(label: "test.blocked-activity")
        queue.async { gate.wait() }
        let recorder = AgentActivityRecorder(fileURL: logURL, queue: queue)
        let result = dispatchToolCall(
            params: CallTool.Parameters(name: "status", arguments: [:]),
            index: index,
            directories: directories,
            time: .live(),
            activity: recorder
        )
        XCTAssertNotEqual(result.isError, true, "the reply came back while the log queue was still blocked")
        XCTAssertFalse(FileManager.default.fileExists(atPath: logURL.path))
        gate.signal()
        recorder.flush()
        XCTAssertEqual(AgentActivityLog.read(from: logURL).count, 1)
    }

    /// The log is not a second analytics path: with it on, the one bucketed
    /// event per call is unchanged and carries none of what the log holds.
    func testLoggingLeavesTheBucketedAnalyticsEventUnchanged() throws {
        final class Spy: AgentCaptureQueryTelemetryRecording {
            var observed: [[String: String]] = []
            func track(_ observation: AgentCaptureQueryObservation) { observed.append(observation.properties) }
        }
        let spy = Spy()
        let original = AgentCaptureQueryTelemetryRuntime.recorder
        AgentCaptureQueryTelemetryRuntime.recorder = spy
        defer { AgentCaptureQueryTelemetryRuntime.recorder = original }

        let arguments: [String: Value] = ["query": .string("annual pricing")]
        _ = dispatchToolCall(
            params: CallTool.Parameters(name: "search", arguments: arguments),
            index: index, directories: directories, time: .live()
        )
        _ = call("search", arguments, recorder: makeRecorder())

        XCTAssertEqual(spy.observed.count, 2)
        XCTAssertEqual(spy.observed[0], spy.observed[1], "logging adds nothing to the analytics event")
        let sent = spy.observed[1].values.joined(separator: " ").lowercased()
        XCTAssertFalse(sent.contains("pricing"))
        XCTAssertFalse(sent.contains("claude"))
        XCTAssertFalse(sent.contains("q4"))
    }
}
