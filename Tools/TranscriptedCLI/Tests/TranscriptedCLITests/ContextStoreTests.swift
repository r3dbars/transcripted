import Darwin
import TranscriptedCaptureKit
import XCTest
@testable import transcripted_cli

final class ContextStoreTests: XCTestCase {
    // MARK: - Agent JSON Schemas & Command Output Contracts

    func testAgentModelsEncodeStableSnakeCaseJSONKeys() throws {
        let item = CLIContextItem(
            kind: .dictation, title: "Morning note", filename: "Dictations_2026-04-07",
            entryId: "dictation-20260407-091500-000", date: "2026-04-07",
            datetime: "2026-04-07T09:15:00-0500", preview: "Ship the note.",
            wordCount: 3, speakers: nil, sourceAppName: "Slack", delivery: "copied"
        )
        let itemJSON = String(data: try JSONEncoder.contextPretty.encode(item), encoding: .utf8)
        XCTAssertTrue(itemJSON?.contains("\"entry_id\" : \"dictation-20260407-091500-000\"") == true)
        XCTAssertTrue(itemJSON?.contains("\"source_app_name\" : \"Slack\"") == true)
        XCTAssertTrue(itemJSON?.contains("\"word_count\" : 3") == true)

        let doc = CLIReadMarkdownDocument(
            kind: .dictation, filename: "Dictations_2026-04-07",
            entryId: "dictation-20260407-091500-000", markdown: "# Morning note\n\nShip the agent path."
        )
        let docJSON = String(data: try JSONEncoder.contextPretty.encode(doc), encoding: .utf8)
        XCTAssertTrue(docJSON?.contains("\"entry_id\" : \"dictation-20260407-091500-000\"") == true)
        XCTAssertTrue(docJSON?.contains("\"markdown\" :") == true)
        XCTAssertFalse(docJSON?.contains("\"utterances\"") == true)
        XCTAssertFalse(docJSON?.contains("\"entries\"") == true)
    }

    func testLiveCommandPrintsTracksAndReadsOnlyNewWordsUntilMeetingsAreDisabled() throws {
        try withDirs { meetingsDir, _, _ in
            let root = meetingsDir.deletingLastPathComponent()
            let session = UUID(), consent = UUID()
            let reader = LiveTranscriptReader(supportRoot: root) { consent }
            let writer = LiveTranscriptWriter(supportRoot: root)
            defer { withExtendedLifetime(writer) {} }
            try writer.begin(sessionID: session, consent: consent)
            try writer.append(sessionID: session, text: "You: Initial words.\n", tentative: "Others: Perhaps")

            func output(_ arguments: [String]) throws -> String {
                try captureStandardOutput {
                    try Live.parse(arguments).run(reader: reader, meetingsFolder: meetingsDir)
                }
            }
            let text = try output([])
            for word in ["recording", "Initial words", "Perhaps", "You", "Others", "Cursor"] {
                XCTAssertTrue(text.contains(word), word)
            }
            let json = try output(["--json"])
            XCTAssertFalse(json.contains(root.path))
            let page = try JSONDecoder().decode(LiveTranscriptPage.self, from: Data(json.utf8))
            XCTAssertEqual(UUID(uuidString: page.sessionID), session)
            XCTAssertTrue(page.note.contains("You") && page.note.contains("Others"))
            XCTAssertFalse(page.updatedAt.isEmpty)
            XCTAssertFalse(page.cursor.isEmpty)

            let continuation = ["--session-id", page.sessionID, "--cursor", page.cursor]
            try writer.append(sessionID: session, text: "Others: Revised words.\n", tentative: "")
            let next = try output(continuation)
            XCTAssertTrue(next.contains("Revised words"))
            XCTAssertFalse(next.contains("Initial words"))
            XCTAssertFalse(next.contains("Perhaps"))
            XCTAssertThrowsError(try output(["--session-id", "bad-id"]))
            XCTAssertThrowsError(try output(["--cursor", "bad-cursor"]))
            let captureID = UUID()
            let saved = "---\ncapture_type: meeting\ncapture_id: \(captureID.uuidString)\n---\n\nSaved words.\n"
            try saved.write(to: meetingsDir.appendingPathComponent("Exact.md"), atomically: true, encoding: .utf8)
            try writer.finish(sessionID: session)
            try writer.complete(sessionID: session, filename: "Exact.md", captureID: captureID)
            let final = try output(continuation)
            XCTAssertTrue(final.contains("Exact"))
            XCTAssertFalse(final.contains("Revised words"))
            try #"{"meetings":false}"#.write(
                to: root.appendingPathComponent("mcp-search-config.json"), atomically: true, encoding: .utf8
            )
            XCTAssertThrowsError(try output(continuation))
        }
    }

    func testReadMeetingAndDictationCommandsEmitJSONAndRawMarkdown() throws {
        try withDirs { meetingsDir, dictationsDir, _ in
            let markdown = makeMeetingMarkdown(
                title: "Product review", date: "2026-04-18",
                body: "[00:03] [Mic/You] Ship the agent path.\n\n[00:08] [System/Speaker 2] Agreed."
            )
            try markdown.write(to: meetingsDir.appendingPathComponent("Product review.md"), atomically: true, encoding: .utf8)
            try makeDictationMarkdown(text: "Fixture dictation.")
                .write(to: dictationsDir.appendingPathComponent("Dictations_2026-04-07.md"), atomically: true, encoding: .utf8)

            let baseArgs = ["--meetings-dir", meetingsDir.path, "--dictations-dir", dictationsDir.path]

            // read-meeting --json strips .md suffix and includes structured transcript fields.
            let meetingOut = try captureStandardOutput { try ReadMeeting.parse(["Product review.md", "--json"] + baseArgs).run() }
            let meetingDoc = try JSONDecoder().decode(CLIReadMarkdownDocument.self, from: Data(meetingOut.utf8))
            XCTAssertEqual(meetingDoc.kind, .meeting)
            XCTAssertEqual(meetingDoc.filename, "Product review")
            XCTAssertEqual(meetingDoc.markdown, markdown)
            XCTAssertEqual(meetingDoc.recording?.date.prefix(10), "2026-04-18")
            XCTAssertEqual(meetingDoc.utterances?.count, 2)
            XCTAssertTrue(Set((meetingDoc.utterances ?? []).map(\.speakerId)).isSubset(of: Set((meetingDoc.speakers ?? []).map(\.id))))

            // Without --json keeps raw markdown verbatim.
            let rawOut = try captureStandardOutput { try ReadMeeting.parse(["Product review"] + baseArgs).run() }
            XCTAssertEqual(rawOut, markdown + "\n")

            // read-dictation --json includes day entries, and --entry-id filters to one entry.
            let dayOut = try captureStandardOutput { try ReadDictation.parse(["Dictations_2026-04-07", "--json"] + baseArgs).run() }
            let dayDoc = try JSONDecoder().decode(CLIReadMarkdownDocument.self, from: Data(dayOut.utf8))
            XCTAssertEqual(dayDoc.kind, .dictation)
            XCTAssertEqual(dayDoc.date, "2026-04-07")
            XCTAssertEqual(dayDoc.entries?.first?.sourceAppName, "Slack")
            XCTAssertNil(dayDoc.utterances)

            let entryOut = try captureStandardOutput {
                try ReadDictation.parse(["Dictations_2026-04-07", "--entry-id", "dictation-20260407-091500-000", "--json"] + baseArgs).run()
            }
            let entryDoc = try JSONDecoder().decode(CLIReadMarkdownDocument.self, from: Data(entryOut.utf8))
            XCTAssertEqual(entryDoc.entryId, "dictation-20260407-091500-000")
            XCTAssertEqual(entryDoc.entries?.map(\.id), ["dictation-20260407-091500-000"])
            XCTAssertTrue(entryDoc.markdown.contains("Fixture dictation."))
        }
    }

    func testRecentAndSearchCommandJSONShapesEmptyHintsAndSpeakerNotes() throws {
        try withDirs { meetingsDir, dictationsDir, _ in
            let baseArgs = ["--meetings-dir", meetingsDir.path, "--dictations-dir", dictationsDir.path]

            let emptyJSONOut = try captureStandardOutput { try ContextRecent.parse(baseArgs + ["--json"]).run() }
            let emptyDoc = try JSONDecoder().decode(CLIContextResultsDocument.self, from: Data(emptyJSONOut.utf8))
            XCTAssertTrue(emptyDoc.results.isEmpty)
            XCTAssertEqual(emptyDoc.searchedDirectories, [meetingsDir.path, dictationsDir.path])
            XCTAssertEqual(emptyDoc.hint?.isEmpty, false)

            var stderr = ""
            let stdout = try captureStandardOutput {
                stderr = try captureStandardError { try ContextRecent.parse(baseArgs).run() }
            }
            XCTAssertEqual(stdout, "")
            XCTAssertTrue(stderr.hasPrefix("No results. Searched: "))

            try makeMeetingMarkdown(title: "Planning", date: "2026-04-06", body: "[00:03] [Mic/You] Roadmap meeting note.")
                .write(to: meetingsDir.appendingPathComponent("Planning.md"), atomically: true, encoding: .utf8)

            let recentOut = try captureStandardOutput { try ContextRecent.parse(baseArgs + ["--json"]).run() }
            let recentItems = try JSONDecoder().decode([CLIContextItem].self, from: Data(recentOut.utf8))
            XCTAssertEqual(recentItems.map(\.title), ["Planning"])

            let speakerAllOut = try captureStandardOutput { try ContextSearch.parse(["roadmap", "--speaker", "You", "--json"] + baseArgs).run() }
            let speakerAllDoc = try JSONDecoder().decode(CLIContextResultsDocument.self, from: Data(speakerAllOut.utf8))
            XCTAssertEqual(speakerAllDoc.results.count, 1)
            XCTAssertEqual(speakerAllDoc.notes, ["Note: --speaker only matches meetings; dictations skipped."])

            let speakerMeetingOut = try captureStandardOutput {
                try ContextSearch.parse(["roadmap", "--kind", "meeting", "--speaker", "You", "--json"] + baseArgs).run()
            }
            let bareItems = try JSONDecoder().decode([CLIContextItem].self, from: Data(speakerMeetingOut.utf8))
            XCTAssertEqual(bareItems.map(\.title), ["Planning"])
        }
    }

    // MARK: - Path-Traversal & Symlink-Escape Rejection

    func testReadMeetingDictationAndWritingRejectTraversalAndSymlinks() throws {
        try withDirs { meetingsDir, dictationsDir, writingDir in
            let outsideDir = meetingsDir.deletingLastPathComponent().appendingPathComponent("outside", isDirectory: true)
            try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

            let outsideMeeting = outsideDir.appendingPathComponent("Escaped.md")
            try makeMeetingMarkdown(title: "Escaped", date: "2026-04-18", body: "[00:03] [Mic/You] secret")
                .write(to: outsideMeeting, atomically: true, encoding: .utf8)
            try FileManager.default.createSymbolicLink(at: meetingsDir.appendingPathComponent("EscapedLink.md"), withDestinationURL: outsideMeeting)

            let outsideDictation = outsideDir.appendingPathComponent("Dictations_2026-04-07.md")
            try makeDictationMarkdown(text: "secret dictation").write(to: outsideDictation, atomically: true, encoding: .utf8)
            try FileManager.default.createSymbolicLink(at: dictationsDir.appendingPathComponent("Dictations_2026-04-07.md"), withDestinationURL: outsideDictation)

            let outsideWriting = outsideDir.appendingPathComponent("Writing_2026-09-25.md")
            try sampleWritingDay.write(to: outsideWriting, atomically: true, encoding: .utf8)
            try FileManager.default.createSymbolicLink(at: writingDir.appendingPathComponent("Writing_2026-09-25.md"), withDestinationURL: outsideWriting)

            let dirs = CLIContextDirectories(meetingDirs: [meetingsDir], dictationDirs: [dictationsDir], writingDirs: [writingDir])
            XCTAssertThrowsError(try CLIContextStore.readMeeting(filename: "../outside/Escaped.md", in: dirs))
            XCTAssertThrowsError(try CLIContextStore.readMeeting(filename: "EscapedLink.md", in: dirs))
            XCTAssertThrowsError(try CLIContextStore.readDictation(filename: "../outside/Dictations_2026-04-07.md", entryId: nil, in: dirs))
            XCTAssertThrowsError(try CLIContextStore.readDictation(filename: "Dictations_2026-04-07.md", entryId: nil, in: dirs))
            XCTAssertThrowsError(try CLIContextStore.readWritingDocument(filename: "../outside/Writing_2026-09-25", entryId: nil, in: dirs))
            XCTAssertThrowsError(try CLIContextStore.readWritingDocument(filename: "Writing_2026-09-25", entryId: nil, in: dirs))

            let traversalCmd = try ReadMeeting.parse([
                "../outside/Escaped", "--meetings-dir", meetingsDir.path, "--dictations-dir", dictationsDir.path, "--json",
            ])
            XCTAssertThrowsError(try captureStandardOutput { try traversalCmd.run() }) { error in
                XCTAssertTrue(String(describing: error).contains("Invalid meeting filename"))
            }
        }
    }

    // MARK: - Date Filters, Search & Malformed Inputs

    func testDateFiltersSpeakerFilteringAndSidecarExclusion() throws {
        try withDirs { meetingsDir, dictationsDir, writingDir in
            try makeMeetingMarkdown(title: "Early Sync", date: "2026-04-05", body: "[00:03] [Mic/You] Roadmap kickoff.")
                .write(to: meetingsDir.appendingPathComponent("Early.md"), atomically: true, encoding: .utf8)
            try makeMeetingMarkdown(title: "Mid Sync", date: "2026-04-10", body: "[00:03] [System/Linus] Roadmap milestone.")
                .write(to: meetingsDir.appendingPathComponent("Mid.md"), atomically: true, encoding: .utf8)
            try makeDictationMarkdown(text: "Roadmap dictation note.", date: "2026-04-07")
                .write(to: dictationsDir.appendingPathComponent("Dictations_2026-04-07.md"), atomically: true, encoding: .utf8)
            try "---\ncapture_type: meeting_summary\ntitle: Summaryonly\ndate: 2026-04-10\n---\n\nRoadmap summary"
                .write(to: meetingsDir.appendingPathComponent("Mid.summary.md"), atomically: true, encoding: .utf8)
            try "# Repo Notes".write(to: meetingsDir.appendingPathComponent("NOTES.md"), atomically: true, encoding: .utf8)

            let dirs = CLIContextDirectories(meetingDirs: [meetingsDir], dictationDirs: [dictationsDir], writingDirs: [writingDir])

            let ranged = CLIContextStore.recent(in: dirs, kind: .all, count: 10, dateFrom: "2026-04-06", dateTo: "2026-04-10")
            XCTAssertEqual(ranged.map(\.filename), ["Mid", "Dictations_2026-04-07"])

            let searchAll = CLIContextStore.search(query: "roadmap", speaker: nil, in: dirs, kind: .all, count: 10, dateFrom: "2026-04-06", dateTo: "2026-04-10")
            XCTAssertEqual(Set(searchAll.map(\.kind)), [.meeting, .dictation])
            XCTAssertFalse(searchAll.contains { $0.filename == "Mid.summary" })

            let bySpeaker = CLIContextStore.search(query: "roadmap", speaker: "Linus", in: dirs, kind: .all, count: 10, dateFrom: nil, dateTo: nil)
            XCTAssertEqual(bySpeaker.map(\.filename), ["Mid"])
            XCTAssertEqual(bySpeaker.first?.preview, "Roadmap milestone.")

            for bad in ["1:bad", "-1:02", "200000000000000000:00", "9223372036854775807"] {
                let md = "---\ncapture_type: meeting\ndate: 2026-04-18\ntime: 09:15:00\nduration: \"\(bad)\"\n---\n## Full Transcript\n\n[00:03] [Mic/You] Ok."
                XCTAssertEqual(CLIContextStore.meetingTranscript(fromMarkdown: md)?.recording.durationSeconds, 0, bad)
            }
            let good = "---\ncapture_type: meeting\ndate: 2026-04-18\ntime: 09:15:00\nduration: \"1:02:03\"\n---\n## Full Transcript\n\n[00:03] [Mic/You] Ok."
            XCTAssertEqual(CLIContextStore.meetingTranscript(fromMarkdown: good)?.recording.durationSeconds, 3_723)
        }
    }

    // MARK: - Writing Day Files

    func testWritingDayFilesInStoreCommandsAndFlatFolderIsolation() throws {
        try withDirs { meetingsDir, dictationsDir, writingDir in
            try sampleWritingDay.write(to: writingDir.appendingPathComponent("Writing_2026-09-25.md"), atomically: true, encoding: .utf8)
            try makeDictationMarkdown(text: "Dictated note.", date: "2026-09-24")
                .write(to: dictationsDir.appendingPathComponent("Dictations_2026-09-24.md"), atomically: true, encoding: .utf8)

            let dirs = CLIContextDirectories(meetingDirs: [meetingsDir], dictationDirs: [dictationsDir], writingDirs: [writingDir])
            XCTAssertEqual(CLIContextStore.recent(in: dirs, kind: .all, count: 10, dateFrom: nil, dateTo: nil).map(\.kind), [.writing, .writing, .dictation])
            XCTAssertTrue(CLIContextStore.recent(in: dirs, kind: .writing, count: 10, dateFrom: "2026-09-26", dateTo: nil).isEmpty)
            XCTAssertEqual(CLIContextStore.search(query: "airpods", speaker: nil, in: dirs, kind: .all, count: 10, dateFrom: nil, dateTo: nil).map(\.kind), [.writing])
            XCTAssertTrue(CLIContextStore.search(query: "airpods", speaker: "You", in: dirs, kind: .all, count: 10, dateFrom: nil, dateTo: nil).isEmpty)

            let days = CLIContextStore.listWritingDays(in: dirs, count: 10, dateFrom: nil, dateTo: nil)
            XCTAssertEqual(days.map(\.filename), ["Writing_2026-09-25"])
            XCTAssertEqual(days.first?.acceptedWordCount, 3)
            XCTAssertEqual(days.first?.sourceApps, ["Notes", "Slack"])

            let pathArgs = ["--meetings-dir", meetingsDir.path, "--dictations-dir", dictationsDir.path, "--writing-dir", writingDir.path]
            let listOut = try captureStandardOutput { try ListWriting.parse(pathArgs + ["--json"]).run() }
            XCTAssertEqual(try JSONDecoder().decode([CLIWritingDaySummary].self, from: Data(listOut.utf8)).map(\.filename), ["Writing_2026-09-25"])

            let readOut = try captureStandardOutput {
                try ReadWriting.parse(["Writing_2026-09-25", "--entry-id", "writing-20260925-160501-002-0b1c2d3e", "--json"] + pathArgs).run()
            }
            let readDoc = try JSONDecoder().decode(CLIReadWritingDocument.self, from: Data(readOut.utf8))
            XCTAssertEqual(readDoc.kind, .writing)
            XCTAssertEqual(readDoc.entries.map(\.id), ["writing-20260925-160501-002-0b1c2d3e"])
            XCTAssertTrue(readOut.contains("\"accepted_word_count\" : 0"))

            let speakerOut = try captureStandardOutput { try ContextSearch.parse(["airpods", "--speaker", "You", "--json"] + pathArgs).run() }
            let speakerDoc = try JSONDecoder().decode(CLIContextResultsDocument.self, from: Data(speakerOut.utf8))
            XCTAssertEqual(speakerDoc.notes, ["Note: --speaker only matches meetings; dictations and writing skipped."])

            // Flat shared folder keeps writing and meetings strictly separated by capture_type.
            let flat = meetingsDir.deletingLastPathComponent().appendingPathComponent("flat", isDirectory: true)
            try FileManager.default.createDirectory(at: flat, withIntermediateDirectories: true)
            try sampleWritingDay.write(to: flat.appendingPathComponent("Writing_2026-09-25.md"), atomically: true, encoding: .utf8)
            try makeMeetingMarkdown(title: "Launch", date: "2026-09-20", body: "[00:03] [Mic/You] Planning.")
                .write(to: flat.appendingPathComponent("Call_2026-09-20_09-15-00.md"), atomically: true, encoding: .utf8)
            let flatDirs = CLIContextDirectories(meetingDirs: [flat], dictationDirs: [flat], writingDirs: [flat])
            XCTAssertEqual(CLIContextStore.recent(in: flatDirs, kind: .meeting, count: 10, dateFrom: nil, dateTo: nil).map(\.filename), ["Call_2026-09-20_09-15-00"])
            XCTAssertThrowsError(try CLIContextStore.readMeeting(filename: "Writing_2026-09-25", in: flatDirs))
            XCTAssertThrowsError(try CLIContextStore.readWritingDocument(filename: "Call_2026-09-20_09-15-00", entryId: nil, in: flatDirs))
        }
    }

    // MARK: - Helpers

    private func withDirs(_ body: (URL, URL, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let meetingsDir = root.appendingPathComponent("meetings", isDirectory: true)
        let dictationsDir = root.appendingPathComponent("dictations", isDirectory: true)
        let writingDir = root.appendingPathComponent("writing", isDirectory: true)
        for dir in [meetingsDir, dictationsDir, writingDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        try body(meetingsDir, dictationsDir, writingDir)
    }

    private func captureStandardOutput(_ body: () throws -> Void) throws -> String {
        try captureDescriptor(STDOUT_FILENO, flush: { fflush(stdout) }, body)
    }

    private func captureStandardError(_ body: () throws -> Void) throws -> String {
        try captureDescriptor(STDERR_FILENO, flush: { fflush(stderr) }, body)
    }

    private func captureDescriptor(_ fd: Int32, flush: () -> Void, _ body: () throws -> Void) throws -> String {
        let pipe = Pipe()
        let saved = dup(fd)
        XCTAssertGreaterThanOrEqual(saved, 0)
        flush()
        dup2(pipe.fileHandleForWriting.fileDescriptor, fd)
        do {
            try body()
            flush()
            dup2(saved, fd)
            close(saved)
            pipe.fileHandleForWriting.closeFile()
            return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        } catch {
            flush()
            dup2(saved, fd)
            close(saved)
            pipe.fileHandleForWriting.closeFile()
            _ = pipe.fileHandleForReading.readDataToEndOfFile()
            throw error
        }
    }

    private func makeMeetingMarkdown(title: String, date: String, body: String) -> String {
        "---\ncapture_type: meeting\ntitle: \(title)\ndate: \(date)\ntime: 09:15:00\nduration: \"0:18\"\n---\n\n# \(title)\n\n## Full Transcript\n\n\(body)"
    }

    private func makeDictationMarkdown(text: String, date: String = "2026-04-07") -> String {
        let compact = date.replacingOccurrences(of: "-", with: "")
        return """
        ---
        title: "Dictations for \(date)"
        date: \(date)
        capture_type: dictation_day
        ---

        # Dictations for \(date)

        ## 9:15 AM - Morning note

        Entry ID: `dictation-\(compact)-091500-000`
        Captured: \(date)T09:15:00-0500
        Source app: Slack
        Delivery: copied
        Words: 2
        Characters: \(text.count)

        \(text)
        """
    }

    private let sampleWritingDay = """
    ---
    title: "Writing for September 25, 2026"
    date: 2026-09-25
    capture_type: writing_day
    format_version: 1
    ---

    # Writing for September 25, 2026

    ## 10:42 AM - Pushing the launch to Thursday so QA

    Entry ID: `writing-20260925-104211-387-4f2a9c1e`
    Captured: 2026-09-25T15:42:11.387Z
    Source app: Slack
    Bundle ID: `com.tinyspeck.slackmacgap`
    Words: 14
    Characters: 71
    Accepted words: 3

    Pushing the launch to Thursday so QA can finish the AirPods pass.

    ## 11:05 AM - Draft the pricing note for Friday

    Entry ID: `writing-20260925-160501-002-0b1c2d3e`
    Captured: 2026-09-25T16:05:01.002Z
    Source app: Notes
    Words: 7
    Characters: 40
    Accepted words: 0

    Draft the pricing note for Friday review
    """
}
