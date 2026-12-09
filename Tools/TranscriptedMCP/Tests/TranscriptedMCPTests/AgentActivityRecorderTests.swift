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

    private func call(
        _ tool: String,
        _ arguments: [String: Value],
        sources: MCPSearchSourcesConfig,
        recorder: AgentActivityRecording
    ) -> CallTool.Result {
        let result = dispatchToolCall(
            params: CallTool.Parameters(name: tool, arguments: arguments),
            index: index,
            directories: directories,
            time: .live(),
            sources: sources,
            activity: recorder
        )
        recorder.flush()
        return result
    }

    private func rawLog() throws -> String {
        try String(contentsOf: logURL, encoding: .utf8)
    }

    // MARK: - What a call writes

    func testSearchRecordsClientAndCountsButNeverTheWordsOrTitles() throws {
        _ = call("search", ["query": .string("annual pricing")], recorder: makeRecorder())
        let entry = try XCTUnwrap(AgentActivityLog.read(from: logURL).first)
        XCTAssertEqual(entry.tool, "search")
        XCTAssertEqual(entry.client, "claude-code")
        XCTAssertNil(entry.summary)
        XCTAssertFalse(entry.failed)
        XCTAssertFalse(entry.blocked)
        XCTAssertEqual(entry.kinds["meeting"], 1)
        XCTAssertEqual(entry.resultCount, entry.kinds.values.reduce(0, +))
        let raw = try rawLog().lowercased()
        for secret in ["annual", "pricing", "q4", "sarah", "2026-11-30_q4"] {
            XCTAssertFalse(raw.contains(secret), "the log kept \(secret)")
        }
    }

    func testMixedRepliesCountEachCaptureOnceByKind() {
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
    }

    func testDayFilesWithoutAKindCountAsTheToolsSourceEvenWhenRenamed() {
        let page = #"{"filename":"renamed-day","items":[{"text":"x"}],"next_offset":null}"#
        let references = AgentActivityEntryBuilder.references(
            inReply: page,
            tool: "read_dictation",
            arguments: ["filename": .string("  renamed-day.md \n")]
        )
        XCTAssertEqual(references, [.init(kind: "dictation", filename: "renamed-day")], "one dictation day, not a meeting plus a dictation")
        let list = AgentActivityEntryBuilder.references(
            inReply: #"{"days":[{"filename":"notes-a"},{"filename":"notes-b"}]}"#,
            tool: "list_writing",
            arguments: [:]
        )
        XCTAssertEqual(list.map(\.kind), ["writing", "writing"])
    }

    func testNestedRepliesAreCountedInAStableOrder() {
        let reply = #"{"zeta":{"kind":"writing","filename":"Writing_2026-11-29"},"alpha":{"kind":"meeting","filename":"m1"},"mid":[{"kind":"dictation","filename":"Dictations_2026-11-30"}]}"#
        for _ in 0..<5 {
            XCTAssertEqual(
                AgentActivityEntryBuilder.references(inReply: reply, tool: "search", arguments: [:]).map(\.kind),
                ["meeting", "dictation", "writing"]
            )
        }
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

    func testReadMeetingCountsOneMeetingAndKeepsNoFilenameOrTitle() throws {
        _ = call("read_meeting", ["filename": .string("2026-11-30_Q4-Pricing-Sync.md")], recorder: makeRecorder())
        let entry = try XCTUnwrap(AgentActivityLog.read(from: logURL).first)
        XCTAssertEqual(entry.tool, "read_meeting")
        XCTAssertNil(entry.summary)
        XCTAssertEqual(entry.kinds, ["meeting": 1])
        XCTAssertEqual(entry.resultCount, 1)
        let raw = try rawLog()
        XCTAssertFalse(raw.contains("Q4"))
        XCTAssertFalse(raw.contains("Pricing"))
    }

    func testWhoIsKeepsNoSpeakerName() throws {
        _ = call("who_is", ["speaker": .string("Sarah")], recorder: makeRecorder())
        let entry = try XCTUnwrap(AgentActivityLog.read(from: logURL).first)
        XCTAssertEqual(entry.tool, "who_is")
        XCTAssertNil(entry.summary)
        XCTAssertFalse(try rawLog().contains("Sarah"))
    }

    func testListNotesKeepOnlyCheckedDays() throws {
        let recorder = makeRecorder()
        _ = call("list_meetings", ["date": .string("2026-11-30")], recorder: recorder)
        _ = call("list_meetings", ["date_from": .string("sk-live-abc123"), "date_to": .string("2026-12-01")], recorder: recorder)
        _ = call("status", [:], recorder: recorder)
        let entries = AgentActivityLog.read(from: logURL)
        XCTAssertEqual(entries.map(\.tool), ["status", "list_meetings", "list_meetings"])
        XCTAssertNil(entries[0].resultCount)
        XCTAssertEqual(entries[1].summary, "until 2026-12-01")
        XCTAssertEqual(entries[2].summary, "2026-11-30")
        XCTAssertEqual(entries[2].kinds, ["meeting": 1])
        XCTAssertFalse(try rawLog().contains("sk-live"))
    }

    func testAFailedReadIsMarkedFailedAndKeepsNothingElse() throws {
        let result = call("read_meeting", ["filename": .string("../secret-plan")], recorder: makeRecorder())
        XCTAssertEqual(result.isError, true)
        let entry = try XCTUnwrap(AgentActivityLog.read(from: logURL).first)
        XCTAssertTrue(entry.failed)
        XCTAssertEqual(entry.kinds, [:])
        XCTAssertNil(entry.resultCount)
        XCTAssertNil(entry.summary)
        XCTAssertFalse(try rawLog().contains("secret-plan"))
    }

    // MARK: - Sources that are off

    func testAReadOfASourceThatIsOffIsLoggedAsBlockedNotAsARead() throws {
        let recorder = makeRecorder()
        let off = MCPSearchSourcesConfig(meetings: false, dictations: false, writing: false)
        let cases: [(String, [String: Value])] = [
            ("read_meeting", ["filename": .string("2026-11-30_Q4-Pricing-Sync.md")]),
            ("read_dictation", ["filename": .string("Dictations_2026-11-30.md")]),
            ("read_writing", ["filename": .string("Writing_2026-11-30.md")]),
            ("list_meetings", [:]),
            ("who_is", ["speaker": .string("Sarah")]),
        ]
        for (tool, arguments) in cases {
            let result = call(tool, arguments, sources: off, recorder: recorder)
            XCTAssertNotEqual(result.isError, true, "the reply itself is unchanged")
        }
        let entries = AgentActivityLog.read(from: logURL)
        XCTAssertEqual(entries.count, cases.count)
        for entry in entries {
            XCTAssertTrue(entry.blocked, "\(entry.tool) was blocked")
            XCTAssertEqual(entry.kinds, [:], "\(entry.tool) read nothing")
            XCTAssertNil(entry.resultCount)
        }
        let raw = try rawLog()
        XCTAssertFalse(raw.contains("Q4"))
        XCTAssertFalse(raw.contains("Dictations_"))
        XCTAssertFalse(raw.contains("Sarah"))
    }

    func testSearchAndRecentContextOnASourceThatIsOffAreLoggedAsBlocked() throws {
        let recorder = makeRecorder()
        let writingOff = MCPSearchSourcesConfig(meetings: true, dictations: true, writing: false)
        let meetingsOff = MCPSearchSourcesConfig(meetings: false, dictations: true, writing: true)
        let allOff = MCPSearchSourcesConfig(meetings: false, dictations: false, writing: false)
        let cases: [(String, [String: Value], MCPSearchSourcesConfig)] = [
            ("search", ["query": .string("pricing"), "kind": .string("writing")], writingOff),
            ("search_meetings", ["query": .string("pricing")], meetingsOff),
            ("recent_context", ["kind": .string("writing")], writingOff),
            ("search", ["query": .string("pricing")], allOff),
            ("recent_context", [:], allOff),
        ]
        for (tool, arguments, sources) in cases {
            let result = call(tool, arguments, sources: sources, recorder: recorder)
            XCTAssertNotEqual(result.isError, true, "the reply itself is unchanged")
        }
        let entries = AgentActivityLog.read(from: logURL)
        XCTAssertEqual(entries.count, cases.count)
        for entry in entries {
            XCTAssertTrue(entry.blocked, "\(entry.tool) was blocked")
            XCTAssertEqual(entry.kinds, [:])
            XCTAssertNil(entry.resultCount)
        }
    }

    func testASearchOverEnabledSourcesWithNoMatchIsNotBlocked() throws {
        let on = MCPSearchSourcesConfig(meetings: true, dictations: true, writing: false)
        _ = call("search", ["query": .string("zzzxqnomatch")], sources: on, recorder: makeRecorder())
        let entry = try XCTUnwrap(AgentActivityLog.read(from: logURL).first)
        XCTAssertFalse(entry.blocked)
    }

    func testAReadOfASourceThatIsOnIsNotBlocked() throws {
        let on = MCPSearchSourcesConfig(meetings: true, dictations: false, writing: false)
        _ = call("read_meeting", ["filename": .string("2026-11-30_Q4-Pricing-Sync.md")], sources: on, recorder: makeRecorder())
        let entry = try XCTUnwrap(AgentActivityLog.read(from: logURL).first)
        XCTAssertFalse(entry.blocked)
        XCTAssertEqual(entry.kinds, ["meeting": 1])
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
        let raw = try rawLog()
        XCTAssertFalse(raw.contains("Qwertyuiop"))
        XCTAssertFalse(raw.contains("Zxcvbnm"))
        XCTAssertEqual(
            AgentActivityEntryBuilder.summary(tool: "add_dictionary_words", arguments: ["words": .object(["term": .string("Qwertyuiop")])]),
            "1 word"
        )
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

    func testInternalCallersAreNotLoggedButTheAnalyticsOptOutStillIs() throws {
        let real = root.appendingPathComponent("real-support", isDirectory: true)
        XCTAssertNil(AgentActivityRecorder.logURL(
            environment: [AgentActivityRecorder.internalCallerEnvironmentKey: "1"],
            realSupportRoot: real
        ))
        XCTAssertEqual(
            AgentActivityRecorder.logURL(
                environment: [AgentCaptureQueryTelemetryConfiguration.disableEnvironmentKey: "1"],
                realSupportRoot: real
            ),
            AgentActivityLog.fileURL(supportRoot: real),
            "turning analytics off doesn't hide an agent's calls from the Agents page"
        )
        let off = AgentActivityRecorder.live(
            environment: [AgentActivityRecorder.internalCallerEnvironmentKey: "1"],
            realSupportRoot: real
        )
        XCTAssertTrue(off is NoAgentActivityRecorder)
        _ = call("status", [:], recorder: off)
        XCTAssertFalse(FileManager.default.fileExists(atPath: AgentActivityLog.fileURL(supportRoot: real).path))
    }

    func testAHarnessRunNeverWritesTheRealSupportFolder() throws {
        let real = root.appendingPathComponent("real-support", isDirectory: true)
        for key in CustomDictionaryLocation.harnessEnvironmentKeys where key != "TRANSCRIPTED_SUPPORT_ROOT" && key != "TRANSCRIPTED_CONTAINER_DIR" {
            XCTAssertNil(
                AgentActivityRecorder.logURL(environment: [key: "/tmp/somewhere"], realSupportRoot: real),
                "\(key) alone means a harness run, which must not write the real log"
            )
        }
        XCTAssertNil(
            AgentActivityRecorder.logURL(
                environment: ["TRANSCRIPTED_SUPPORT_ROOT": real.path + "/", "TRANSCRIPTED_DATA_DIR": "/tmp/x"],
                realSupportRoot: real
            ),
            "a harness can't name the real folder as its own"
        )
        let isolated = root.appendingPathComponent("isolated", isDirectory: true)
        XCTAssertEqual(
            AgentActivityRecorder.logURL(
                environment: ["TRANSCRIPTED_SUPPORT_ROOT": isolated.path, "TRANSCRIPTED_DATA_DIR": "/tmp/x"],
                realSupportRoot: real
            ),
            AgentActivityLog.fileURL(supportRoot: isolated)
        )
        XCTAssertEqual(
            AgentActivityRecorder.logURL(environment: [:], realSupportRoot: real),
            AgentActivityLog.fileURL(supportRoot: real),
            "a normal run writes the real log"
        )
    }

    func testAContainerIsTheWholeSupportFolderAsInTheApp() {
        let real = root.appendingPathComponent("real-support", isDirectory: true)
        let container = root.appendingPathComponent("container", isDirectory: true)
        XCTAssertEqual(
            TranscriptedMCP.supportRoot(environment: ["TRANSCRIPTED_CONTAINER_DIR": container.path], defaultRoot: real).path,
            container.standardizedFileURL.path
        )
        XCTAssertEqual(
            AgentActivityRecorder.logURL(environment: ["TRANSCRIPTED_CONTAINER_DIR": container.path], realSupportRoot: real),
            AgentActivityLog.fileURL(supportRoot: container.standardizedFileURL)
        )
        XCTAssertEqual(
            TranscriptedMCP.supportRoot(environment: ["TRANSCRIPTED_CONTAINER_DIR": "relative/dir"], defaultRoot: real),
            real,
            "a relative container is ignored, as in the app"
        )
        XCTAssertNil(
            AgentActivityRecorder.logURL(environment: ["TRANSCRIPTED_CONTAINER_DIR": "relative/dir"], realSupportRoot: real),
            "and then the run still counts as a harness, so nothing is written"
        )
    }

    func testCallsPastThePendingCapAreDroppedNotQueued() throws {
        let gate = DispatchSemaphore(value: 0)
        let queue = DispatchQueue(label: "test.capped-activity")
        queue.async { gate.wait() }
        let recorder = AgentActivityRecorder(fileURL: logURL, queue: queue)
        let params = CallTool.Parameters(name: "status", arguments: [:])
        let reply = textResult("ok")
        for _ in 0..<(AgentActivityRecorder.maxPendingCalls + 10) {
            recorder.record(params: params, result: reply, blocked: false)
        }
        gate.signal()
        queue.sync {}
        XCTAssertEqual(AgentActivityLog.read(from: logURL).count, AgentActivityRecorder.maxPendingCalls)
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
