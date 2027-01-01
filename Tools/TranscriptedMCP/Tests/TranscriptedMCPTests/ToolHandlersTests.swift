import MCP
import TranscriptedCaptureKit
import XCTest
@testable import transcripted_mcp

final class ToolHandlersTests: XCTestCase {
    var index: TranscriptIndex!
    var tempDir: URL!
    private var telemetry: RecordingAgentCaptureQueryTelemetry!

    private var fixedTime: MCPTimeContext {
        let tz = TimeZone(identifier: "America/Chicago")!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = tz
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 28, hour: 12))!
        return MCPTimeContext(now: now, timeZone: tz)
    }

    override func setUp() {
        super.setUp()
        tempDir = makeTempDir()
        index = try! TranscriptIndex(indexDir: tempDir)
        telemetry = RecordingAgentCaptureQueryTelemetry()
        AgentCaptureQueryTelemetryRuntime.recorder = telemetry
        let emptyAppSupport = tempDir!
        AgentCaptureQueryTelemetryRuntime.buildIdentity = {
            .resolve(environment: [:], bundleInfo: nil, appSupportDirectory: emptyAppSupport)
        }
    }

    override func tearDown() {
        AgentCaptureQueryTelemetryRuntime.recorder = AgentCaptureQueryTelemetry.shared
        AgentCaptureQueryTelemetryRuntime.buildIdentity = { .resolve() }
        telemetry = nil
        index = nil
        removeTempDir(tempDir)
        super.tearDown()
    }

    func testLiveTranscriptPagesFollowTheSameMeetingWithoutLoggingContent() throws {
        let session = UUID(), consent = UUID(), captureID = UUID()
        let writer = LiveTranscriptWriter(supportRoot: tempDir)
        defer { withExtendedLifetime(writer) {} }
        try writer.begin(sessionID: session, consent: consent)
        try writer.append(sessionID: session, text: "You: First turn.\n", tentative: "Others: Maybe")
        let reader = LiveTranscriptReader(supportRoot: tempDir) { consent }
        let directories = TranscriptedDataDirectories(meetingsDir: tempDir, dictationsDir: tempDir, indexDir: tempDir)
        func live(_ arguments: [String: Value] = [:], enabled: Bool = true) -> CallTool.Result {
            dispatchToolCall(
                params: CallTool.Parameters(name: "live_transcript", arguments: arguments),
                index: index, directories: directories, time: fixedTime,
                sources: MCPSearchSourcesConfig(meetings: enabled), liveReader: reader
            )
        }

        let first = live()
        let page = try decode(LiveTranscriptPage.self, from: first)
        XCTAssertEqual(UUID(uuidString: page.sessionID), session)
        XCTAssertEqual(page.status, "recording")
        XCTAssertTrue(page.note.contains("You") && page.note.contains("Others"))
        XCTAssertTrue(page.text.contains("First turn"))
        XCTAssertTrue(page.tentative.contains("Maybe"))
        XCTAssertFalse(page.cursor.isEmpty)
        XCTAssertFalse(page.updatedAt.isEmpty)
        XCTAssertFalse(try resultText(first).contains(tempDir.path))
        let continuation: [String: Value] = ["session_id": .string(page.sessionID), "cursor": .string(page.cursor)]
        try writer.append(sessionID: session, text: "Others: Next turn.\n", tentative: "")
        let next = live(continuation)
        let delta = try decode(LiveTranscriptPage.self, from: next)
        XCTAssertTrue(delta.text.contains("Next turn"))
        XCTAssertFalse(delta.text.contains("First turn"))
        XCTAssertTrue(delta.tentative.isEmpty)
        XCTAssertEqual(try decode(LiveTranscriptPage.self, from: live(continuation, enabled: false)).text, delta.text)
        XCTAssertTrue(telemetry.observations.isEmpty)

        let activity = AgentActivityEntryBuilder.entry(
            params: CallTool.Parameters(name: "live_transcript", arguments: continuation),
            result: next, client: nil, at: fixedTime.now
        )
        XCTAssertTrue(AgentActivityEntryBuilder.isLogged(tool: activity.tool))
        let log = String(decoding: try JSONEncoder().encode(activity), as: UTF8.self)
        for secret in [page.sessionID, page.cursor, "Next turn"] {
            XCTAssertFalse(log.contains(secret))
        }

        let invalidArguments: [[String: Value]] = [
            ["session_id": .string(" ")], ["cursor": .int(0)], ["filename": .string("other")],
        ]
        for invalid in invalidArguments {
            XCTAssertEqual(live(invalid).isError, true)
        }

        try writer.finish(sessionID: session)
        XCTAssertEqual(try decode(LiveTranscriptPage.self, from: live(continuation)).status, "transcribing")
        let saved = "---\ncapture_type: meeting\ncapture_id: \(captureID.uuidString)\n---\n\n## Full Transcript\n\nSaved words.\n"
        try saved.write(to: tempDir.appendingPathComponent("Saved.md"), atomically: true, encoding: .utf8)
        try writer.complete(sessionID: session, filename: "Saved.md", captureID: captureID)
        let final = try decode(LiveTranscriptPage.self, from: live(continuation))
        XCTAssertEqual(final.status, "final")
        XCTAssertTrue(final.text.isEmpty && final.tentative.isEmpty)
        let filename = try XCTUnwrap(final.finalFilename)
        let read = try handleReadMeeting(
            params: CallTool.Parameters(name: "read_meeting", arguments: ["filename": .string(filename)]),
            meetingDirs: [tempDir], time: fixedTime
        )
        XCTAssertEqual(try resultText(read), saved)
    }

    // MARK: - read_meeting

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

        let full = try readMeeting(["filename": .string("Call_2026-03-26_16-04-11"), "offset": .int(2), "limit": .int(2)])
        XCTAssertNotEqual(full.isError, true)
        let page = try decode(MeetingTranscriptPage.self, from: full)
        XCTAssertEqual(page.totalUtterances, 6)
        XCTAssertEqual(page.offset, 2)
        XCTAssertEqual(page.returned, 2)
        XCTAssertTrue(page.truncated)
        XCTAssertEqual(page.nextOffset, 4)
        XCTAssertEqual(page.utterances.map(\.text), ["Utterance number 2", "Utterance number 3"])
        XCTAssertTrue(try XCTUnwrap(page.frontmatter).contains("title: \"Roadmap Sync\""))
        XCTAssertTrue(page.hint.contains("offset=4"))

        let transcript = try readMeeting(["filename": .string("Call_2026-03-26_16-04-11"), "section": .string("transcript"), "limit": .int(3)])
        let transcriptPage = try decode(MeetingTranscriptPage.self, from: transcript)
        XCTAssertNil(transcriptPage.frontmatter)
        XCTAssertEqual(transcriptPage.returned, 3)
        XCTAssertEqual(transcriptPage.nextOffset, 3)

        let pastEnd = try decode(
            MeetingTranscriptPage.self,
            from: try readMeeting(["filename": .string("Call_2026-03-26_16-04-11"), "offset": .int(50), "limit": .int(5)])
        )
        XCTAssertEqual(pastEnd.returned, 0)
        XCTAssertFalse(pastEnd.truncated)
        XCTAssertNil(pastEnd.nextOffset)
        XCTAssertTrue(pastEnd.hint.contains("past the end"))
    }

    func testReadMeetingOversizedTranscriptAutoTruncatesWithNextOffset() throws {
        let filler = String(repeating: "budget planning detail ", count: 14)
        let utterances = makeSequentialUtterances(count: 200) { "Utterance \($0): \(filler)" }
        try writeFixture(makeFixtureJSON(date: "2026-03-26T16:04:11-0500", utterances: utterances), filename: "Call_2026-03-26_16-04-11", to: tempDir)

        let result = try readMeeting(["filename": .string("Call_2026-03-26_16-04-11")])
        XCTAssertNotEqual(result.isError, true)
        let page = try decode(MeetingTranscriptPage.self, from: result)
        XCTAssertEqual(page.totalUtterances, 200)
        XCTAssertTrue(page.truncated)
        XCTAssertGreaterThan(page.returned, 0)
        XCTAssertLessThan(page.returned, 200)
        let nextOffset = try XCTUnwrap(page.nextOffset)
        XCTAssertEqual(nextOffset, page.returned)
        XCTAssertTrue(page.hint.contains("offset=\(nextOffset)"))
    }

    // MARK: - who_is & Name Variants

    func testWhoIsReturnsSpeakerProfileAndTracksTelemetry() throws {
        try writeFixture(makeFixtureJSON(title: "Roadmap Sync", date: "2026-03-26T16:04:11-0500"), filename: "Call_2026-03-26_16-04-11", to: tempDir)
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        let foundParams = CallTool.Parameters(name: "who_is", arguments: ["speaker": .string("Jenny")])
        let foundResult = try withAgentCaptureQueryTelemetry(params: foundParams) {
            try handleWhoIs(params: foundParams, index: index)
        }
        XCTAssertNotEqual(foundResult.isError, true)
        let profile = try decode(PersonProfile.self, from: foundResult)
        XCTAssertEqual(profile.name, "Jenny Wen")
        XCTAssertEqual(profile.meetingCount, 1)

        // Snake-case wire contract check.
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(resultText(foundResult).utf8)) as? [String: Any])
        XCTAssertEqual(raw["meeting_count"] as? Int, 1)
        XCTAssertNotNil(raw["total_word_count"])
        XCTAssertNil(raw["meetingCount"])
        let firstMeeting = try XCTUnwrap((raw["recent_meetings"] as? [[String: Any]])?.first)
        XCTAssertNotNil(firstMeeting["word_count"])
        XCTAssertNotNil(firstMeeting["other_speakers"])
        XCTAssertEqual(telemetry.observations.last?.toolKind, "speaker_lookup")
        XCTAssertEqual(telemetry.observations.last?.result, "success")

        let missingParams = CallTool.Parameters(name: "who_is", arguments: ["speaker": .string("Nobody Known")])
        let missingResult = try withAgentCaptureQueryTelemetry(params: missingParams) {
            try handleWhoIs(params: missingParams, index: index)
        }
        XCTAssertNotEqual(missingResult.isError, true)
        XCTAssertTrue(try resultText(missingResult).contains("No meetings found"))
        XCTAssertEqual(telemetry.observations.last?.result, "empty_not_found")
    }

    func testWhoIsMatchesNameVariantsAndAvoidsSubstringCollisions() throws {
        let fixtures: [(String, String, String, [(String, String, String?)], [(String, Double, Double, String)])] = [
            ("Call_2026-03-26_10-00-00", "Design Sync", "2026-03-26T10:00:00-0500",
             [("mic_0", "You", nil), ("system_0", "Jenny Wen", nil)], [("system_0", 0, 5, "Design review")]),
            ("Call_2026-03-27_10-00-00", "Backend Sync", "2026-03-27T10:00:00-0500",
             [("mic_0", "You", nil), ("system_0", "Daniel Reyes", nil), ("system_1", "Jordan Price", nil)],
             [("system_0", 0, 5, "API ready"), ("system_1", 5, 10, "Ship it")]),
            ("Call_2026-03-28_10-00-00", "Infra Sync", "2026-03-28T10:00:00-0500",
             [("mic_0", "You", nil), ("system_0", "Michael Smith", nil)], [("system_0", 0, 5, "Cluster upgraded")]),
            ("Call_2026-03-29_10-00-00", "Sales Sync", "2026-03-29T10:00:00-0500",
             [("mic_0", "You", nil), ("system_0", "Mike Jones", nil)], [("system_0", 0, 5, "Pipeline check")]),
        ]
        for (file, title, date, speakers, utterances) in fixtures {
            try writeFixture(makeFixtureJSON(title: title, date: date, speakers: speakers, utterances: utterances), filename: file, to: tempDir)
        }
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        let jen = try decode(PersonProfile.self, from: try handleWhoIs(params: CallTool.Parameters(name: "who_is", arguments: ["speaker": .string("Jennifer")]), index: index))
        XCTAssertEqual(jen.name, "Jenny Wen")
        XCTAssertEqual(jen.meetingCount, 1)

        // Whole-word nickname: Dan -> Daniel Reyes, never Jordan Price.
        XCTAssertTrue(SpeakerNameMatcher("Dan").matches("Daniel Reyes"))
        XCTAssertFalse(SpeakerNameMatcher("Dan").matches("Jordan Price"))
        let dan = try decode(PersonProfile.self, from: try handleWhoIs(params: CallTool.Parameters(name: "who_is", arguments: ["speaker": .string("Dan")]), index: index))
        XCTAssertEqual(dan.name, "Daniel Reyes")
        XCTAssertEqual(dan.meetingCount, 1)

        // Full-name variant: Mike Smith -> Michael Smith, never Mike Jones.
        let mike = try decode(PersonProfile.self, from: try handleWhoIs(params: CallTool.Parameters(name: "who_is", arguments: ["speaker": .string("Mike Smith")]), index: index))
        XCTAssertEqual(mike.name, "Michael Smith")
        XCTAssertEqual(mike.meetingCount, 1)

        // LIKE wildcards in speaker names are escaped as literals.
        let wildcard = SpeakerNameMatcher("100%_x").sqlCondition(column: "label")
        XCTAssertTrue(wildcard.bindings.contains("100\\%\\_x %"))
        XCTAssertTrue(wildcard.sql.contains("ESCAPE"))
    }

    // MARK: - read_dictation

    func testReadDictationFullReadWindowingOverflowAndEntryId() throws {
        let entries: [(id: String, createdAt: String, title: String, text: String, sourceAppName: String, delivery: String)] = [
            ("dictation-20260407-091500-000", "2026-04-07T09:15:00-0500", "First note", "Alpha text for the morning", "Slack", "copied"),
            ("dictation-20260407-120000-000", "2026-04-07T12:00:00-0500", "Second note", "Beta text for midday", "Mail", "pasted"),
            ("dictation-20260407-183000-000", "2026-04-07T18:30:00-0500", "Third note", "Gamma text for the evening", "Notes", "copied"),
        ]
        let content = makeDictationDayJSON(entries: entries)
        try writeFixture(content, filename: "Dictations_2026-04-07", to: tempDir)

        let full = try readDictation(["filename": .string("Dictations_2026-04-07")])
        XCTAssertNotEqual(full.isError, true)
        XCTAssertEqual(try resultText(full), content)
        XCTAssertEqual(telemetry.observations.last?.captureKind, "dictation")

        let page = try decode(DictationDayPage.self, from: try readDictation(["filename": .string("Dictations_2026-04-07"), "offset": .int(1), "limit": .int(1)]))
        XCTAssertEqual(page.totalEntries, 3)
        XCTAssertEqual(page.returned, 1)
        XCTAssertTrue(page.truncated)
        XCTAssertEqual(page.nextOffset, 2)
        XCTAssertEqual(page.entries.map(\.title), ["Second note"])
        XCTAssertTrue(page.hint.contains("offset=2"))

        let hugePage = try decode(DictationDayPage.self, from: try readDictation(["filename": .string("Dictations_2026-04-07"), "offset": .int(1), "limit": .int(Int.max)]))
        XCTAssertEqual(hugePage.returned, 2)
        XCTAssertFalse(hugePage.truncated)
        XCTAssertNil(hugePage.nextOffset)

        let single = try readDictation([
            "filename": .string("Dictations_2026-04-07"),
            "entry_id": .string("dictation-20260407-091500-000"),
            "offset": .int(1),
            "limit": .int(1),
        ])
        XCTAssertNotEqual(single.isError, true)
        let singleText = try resultText(single)
        XCTAssertTrue(singleText.hasPrefix("# First note"))
        XCTAssertTrue(singleText.contains("Alpha text for the morning"))
        XCTAssertFalse(singleText.contains("total_entries"))

        assertError(
            try readDictation(["filename": .string("Dictations_2026-04-07"), "entry_id": .string("dictation-missing")]),
            contains: ["Entry not found"]
        )
    }

    // MARK: - Date-Range Filters

    func testSearchAndListRespectDateRangeFiltersAndEchoEmptyWindow() throws {
        for (title, date, file) in [
            ("Early Sync", "2026-11-10T10:00:00-0600", "Call_2026-11-10_10-00-00"),
            ("Mid Sync", "2026-11-20T10:00:00-0600", "Call_2026-11-20_10-00-00"),
            ("Yesterday Sync", "2026-11-27T10:00:00-0600", "Call_2026-11-27_10-00-00"),
        ] {
            try writeFixture(makeFixtureJSON(title: title, date: date, utterances: [("system_0", 0, 5, "Discussing launch readiness")]), filename: file, to: tempDir)
        }
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        let fromDecoded = try decode(
            ContextSearchResult.self,
            from: try handleSearch(params: CallTool.Parameters(name: "search", arguments: ["query": .string("launch"), "date_from": .string("2026-11-20")]), index: index, meetingDirs: [tempDir], time: fixedTime)
        )
        XCTAssertEqual(Set(fromDecoded.results.map(\.filename)), ["Call_2026-11-20_10-00-00", "Call_2026-11-27_10-00-00"])

        let toDecoded = try decode(
            ContextSearchResult.self,
            from: try handleSearch(params: CallTool.Parameters(name: "search", arguments: ["query": .string("launch"), "date_to": .string("2026-11-20")]), index: index, meetingDirs: [tempDir], time: fixedTime)
        )
        XCTAssertEqual(Set(toDecoded.results.map(\.filename)), ["Call_2026-11-10_10-00-00", "Call_2026-11-20_10-00-00"])

        let yesterday = try handleRecentContext(params: CallTool.Parameters(name: "recent_context", arguments: ["date": .string("yesterday")]), index: index, meetingDirs: [tempDir], dictationDirs: [tempDir], time: fixedTime)
        let recentObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(resultText(yesterday).utf8)) as? [String: Any])
        XCTAssertEqual(recentObj["date_range"] as? [String: String], ["from": "2026-11-27", "to": "2026-11-27"])
        let items = try XCTUnwrap(recentObj["items"] as? [[String: Any]])
        XCTAssertEqual(items.compactMap { $0["filename"] as? String }, ["Call_2026-11-27_10-00-00"])

        let emptyList = try handleListMeetings(params: CallTool.Parameters(name: "list_meetings", arguments: ["date": .string("2026-10-01")]), index: index, meetingDirs: [tempDir], time: fixedTime)
        let emptyPayload = try decode(EmptyQueryResult.self, from: emptyList)
        XCTAssertEqual(emptyPayload.indexedMeetings, 3)
        XCTAssertEqual(emptyPayload.dateRange?.from, "2026-10-01")
        XCTAssertTrue(emptyPayload.hint.contains("No meetings matched"))
    }

    // MARK: - Missing & Invalid Input Error Contracts

    func testInvalidInputAndFileErrorContractsAndTelemetry() throws {
        // Blank search query emits invalid_input telemetry.
        let blankSearch = CallTool.Parameters(name: "search", arguments: ["query": .string("   ")])
        assertError(try withAgentCaptureQueryTelemetry(params: blankSearch) {
            try handleSearch(params: blankSearch, index: index, meetingDirs: [tempDir], time: fixedTime)
        }, contains: ["query"])
        XCTAssertEqual(telemetry.observations.last?.result, "invalid_input")

        // Unknown enum values, bad numbers, unknown argument suggestions, and invalid dates.
        assertError(try handleSearch(params: CallTool.Parameters(name: "search", arguments: ["query": .string("x"), "kind": .string("notes")]), index: index, meetingDirs: [tempDir], time: fixedTime), contains: ["kind must be one of", "\"meeting\"", "\"writing\""])
        assertError(try handleSearch(params: CallTool.Parameters(name: "search", arguments: ["query": .string("x"), "mode": .string("fuzzy")]), index: index, meetingDirs: [tempDir], time: fixedTime), contains: ["mode must be one of", "\"hybrid\"", "\"lexical\""])
        assertError(try readMeeting(["filename": .string("Call_x"), "section": .string("summary")]), contains: ["section must be one of", "\"full\"", "\"transcript\"", "\"speakers\""])
        assertError(try handleListMeetings(params: CallTool.Parameters(name: "list_meetings", arguments: ["count": .int(0)]), index: index, meetingDirs: [tempDir], time: fixedTime), contains: ["count must be at least 1"])
        assertError(try handleRecentContext(params: CallTool.Parameters(name: "recent_context", arguments: ["count": .string("ten")]), index: index, meetingDirs: [tempDir], dictationDirs: [tempDir], time: fixedTime), contains: ["count must be a whole number"])
        assertError(try readMeeting(["filename": .string("Call_x"), "offset": .int(-5)]), contains: ["offset must be at least 0"])
        assertError(try handleSearch(params: CallTool.Parameters(name: "search", arguments: ["query": .string("x"), "max_results": .int(2)]), index: index, meetingDirs: [tempDir], time: fixedTime), contains: ["Unknown argument \"max_results\"", "Did you mean \"count\"?"])
        assertError(try handleWhoIs(params: CallTool.Parameters(name: "who_is", arguments: ["name": .string("Jenny")]), index: index), contains: ["Did you mean \"speaker\"?"])
        assertError(try handleWhoIs(params: CallTool.Parameters(name: "who_is", arguments: [:]), index: index), contains: ["Missing required parameter: speaker"])
        assertError(try handleListMeetings(params: CallTool.Parameters(name: "list_meetings", arguments: ["date": .string("2026-13-45")]), index: index, meetingDirs: [tempDir], time: fixedTime), contains: ["2026-13-45", "Today is 2026-11-28"])
        assertError(try handleRecentContext(params: CallTool.Parameters(name: "recent_context", arguments: ["date_from": .string("2026-11-27"), "date_to": .string("2026-11-01")]), index: index, meetingDirs: [tempDir], dictationDirs: [tempDir], time: fixedTime), contains: ["is after date_to"])
        assertError(try handleListMeetings(params: CallTool.Parameters(name: "list_meetings", arguments: ["date": .string("2026-11-27"), "date_from": .string("2026-11-01")]), index: index, meetingDirs: [tempDir], time: fixedTime), contains: ["not both"])

        // Missing file suggests close matches; traversal fails closed; entry_id alone hints day file.
        try writeFixture(makeFixtureJSON(title: "Pricing Review", date: "2026-11-27T10:00:00-0600"), filename: "Call_2026-11-27_10-00-00", to: tempDir)
        let missingParams = CallTool.Parameters(name: "read_meeting", arguments: ["filename": .string("Pricing Review")])
        assertError(try withAgentCaptureQueryTelemetry(params: missingParams) {
            try handleReadMeeting(params: missingParams, meetingDirs: [tempDir])
        }, contains: ["Meeting not found", "Call_2026-11-27_10-00-00"])
        XCTAssertEqual(telemetry.observations.last?.result, "empty_not_found")

        let escapeParams = CallTool.Parameters(name: "read_meeting", arguments: ["filename": .string("../outside/Secret")])
        assertError(try withAgentCaptureQueryTelemetry(params: escapeParams) {
            try handleReadMeeting(params: escapeParams, meetingDirs: [tempDir])
        }, contains: ["Invalid filename"])
        XCTAssertEqual(telemetry.observations.last?.result, "invalid_input")

        assertError(try readDictation(["filename": .string("../outside/Dictations_2026-04-07")]), contains: ["Invalid filename"])
        assertError(try readDictation(["entry_id": .string("dictation-20261127-182333-000")]), contains: ["Missing required parameter: filename", "Dictations_2026-11-27"])
    }

    private func readMeeting(_ arguments: [String: Value]) throws -> CallTool.Result {
        try handleReadMeeting(params: CallTool.Parameters(name: "read_meeting", arguments: arguments), meetingDirs: [tempDir])
    }

    private func readDictation(_ arguments: [String: Value]) throws -> CallTool.Result {
        try handleReadDictation(params: CallTool.Parameters(name: "read_dictation", arguments: arguments), dictationDirs: [tempDir])
    }

    private func decode<T: Decodable>(_ type: T.Type, from result: CallTool.Result) throws -> T {
        try JSONDecoder().decode(type, from: Data(resultText(result).utf8))
    }

    private func assertError(_ result: CallTool.Result, contains needles: [String], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(result.isError, true, file: file, line: line)
        let text = (try? resultText(result)) ?? ""
        for needle in needles {
            XCTAssertTrue(text.contains(needle), "Expected error \(text) to contain \(needle)", file: file, line: line)
        }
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
