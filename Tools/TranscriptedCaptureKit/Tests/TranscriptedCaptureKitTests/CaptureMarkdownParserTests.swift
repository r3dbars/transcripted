import XCTest
@testable import TranscriptedCaptureKit

final class CaptureMarkdownParserTests: XCTestCase {
    // MARK: - Frontmatter & Titles

    func testEscapedSpeakerNameAndTitleRetainPersistentIdentity() throws {
        let markdown = #"""
        ---
        capture_type: meeting
        title: "Review \"quoted\" C:\\Notes"
        speakers:
          - id: "4"
            channel: "system"
            name: "Alex \"Q\" \\ Lab"
            db_id: "persistent-4"
            name_source: "user"
            confidence: "high"
        ---
        ## Transcript

        **00:00** [System/Alex "Q" \ Lab]
        Fixture words.
        """#
        let parsed = try XCTUnwrap(CaptureMarkdownParser.parseMeeting(from: markdown))
        let speaker = try XCTUnwrap(parsed.speakers.first)
        XCTAssertEqual(speaker.id, "system_4")
        XCTAssertEqual(speaker.persistentSpeakerId, "persistent-4")
        XCTAssertEqual(speaker.confidence, "high")
        XCTAssertEqual(speaker.nameSource, "user")
        XCTAssertEqual(CaptureMarkdown.extractTitle(from: markdown), #"Review "quoted" C:\Notes"#)

        for title in ["Chris'", #"'single quoted'"#, #""unterminated"#, #""extra" suffix"#] {
            let doc = "---\ntitle: \(title)\n---\nBody.\n"
            XCTAssertEqual(CaptureMarkdown.extractTitle(from: doc), title)
            XCTAssertEqual(CaptureMarkdownParser.parseFrontmatter(from: doc)?.values["title"], title)
        }
    }

    func testParseFrontmatterListsNestedFieldsColonsAndDisplayTitle() throws {
        let markdown = """
        ---
        capture_type: meeting
        title: "Q3: Release QA"
        transcription_language: "auto"
        transcription_language_resolution: detected
        transcription_language_resolved: "fi"
        sources:
          - mic
          - system_audio
        tags: [release, qa]
        speakers:
          - id: "0"
            channel: system
            name: "Alex"
            confidence: high
        ---
        ## Transcript
        Body
        """
        let doc = try XCTUnwrap(CaptureMarkdownParser.parseFrontmatter(from: markdown))
        XCTAssertEqual(doc.values["title"], "Q3: Release QA")
        XCTAssertEqual(doc.values["sources"], "mic, system_audio")
        XCTAssertEqual(doc.values["tags"], "release, qa")
        XCTAssertEqual(doc.values["transcription_language_resolved"], "fi")
        XCTAssertNil(doc.values["channel"])
        XCTAssertNil(doc.values["name"])
        XCTAssertNil(doc.values["confidence"])

        let aiTitled = "---\ntitle: \"Meeting with Priya\"\ncapture_type: meeting\nai_title: \"Billing switch\"\nai_title_replaces: \"Meeting with Priya\"\n---\nbody\n"
        XCTAssertEqual(CaptureMarkdown.displayTitle(from: aiTitled), "Billing switch")
        XCTAssertEqual(CaptureMarkdown.extractTitle(from: aiTitled), "Meeting with Priya")
        XCTAssertEqual(CaptureMarkdown.displayTitle(from: aiTitled.replacingOccurrences(of: "title: \"Meeting with Priya\"\n", with: "title: \"Board prep\"\n")), "Board prep")
        XCTAssertEqual(CaptureMarkdown.displayTitle(from: aiTitled.replacingOccurrences(of: "capture_type: meeting\n", with: "capture_type: meeting\ntitle_set_by_user: true\n")), "Meeting with Priya")
        XCTAssertEqual(CaptureMarkdown.displayTitle(from: "---\ntitle: \"Old\"\ntitle: \"New\"\n---\n"), "New")
        XCTAssertEqual(CaptureMarkdown.extractTitle(from: "---\ntitle: \"Top\"\nspeakers:\n  - title: \"Nested\"\n---\n"), "Top")
        XCTAssertNil(CaptureMarkdown.displayTitle(from: "---\r\ntitle: \"CRLF\"\r\n---\r\nbody\r\n"))
    }

    // MARK: - v1 & v2 Meeting Transcript Parsing

    func testParseMeetingV1LegacyAndStyledTranscripts() throws {
        let legacy = """
        ---
        capture_type: meeting
        date: 2026-04-18
        time: 09:15:00
        duration: "30:00"
        dropped_segments: 2
        transcription_engine: parakeet_local
        diarization_engine: nemotron_offline
        voiceprint_model: "redimnet2-b4"
        gap_events:
          - "Audio gap at 00:42 (1.5s)"
        speakers:
          - id: "0"
            channel: system
            db_id: "80FB272B-6061-4FC4-8408-3F7A974C59DB"
            name: "Jenny Wen"
            confidence: high
            source: db_scan
            name_source: call_app
            future_field: "ignored by parser"
        ---
        ## Full Transcript

        [00:00] [Mic/You] Good morning everyone

        [00:05] [System/Jenny Wen] Let's discuss the product roadmap
        """
        let parsed = try XCTUnwrap(CaptureMarkdownParser.parseMeeting(from: legacy))
        XCTAssertEqual(parsed.datetime, "2026-04-18T09:15:00")
        XCTAssertEqual(parsed.durationSeconds, 1800)
        XCTAssertEqual(parsed.droppedSegments, 2)
        XCTAssertEqual(parsed.sttEngine, "parakeet_local")
        XCTAssertEqual(parsed.diarizationEngine, "nemotron_offline")
        XCTAssertEqual(parsed.voiceprintModel, "redimnet2-b4")
        XCTAssertEqual(parsed.utterances.map(\.speakerId), ["mic_0", "system_0"])
        let remote = try XCTUnwrap(parsed.speakers.first(where: { $0.id == "system_0" }))
        XCTAssertEqual(remote.persistentSpeakerId, "80FB272B-6061-4FC4-8408-3F7A974C59DB")
        XCTAssertEqual(remote.nameSource, "call_app")
        XCTAssertEqual(remote.wordCount, 5)

        let styled = """
        ---
        title: "Meeting with Alex"
        capture_type: meeting
        format_version: 1
        date: 2026-04-18
        time: 09:15:00
        duration: "0:18"
        transcript_style: styled
        ---
        ## Transcript

        **00:03 [Mic/You]**
        Styled entry text here.

        **00:07 [System/Alex]**
        Reply from the other side.
        """
        let parsedStyled = try XCTUnwrap(CaptureMarkdownParser.parseMeeting(from: styled))
        XCTAssertEqual(parsedStyled.formatVersion, 1)
        XCTAssertEqual(parsedStyled.transcriptStyle, "styled")
        XCTAssertEqual(parsedStyled.utterances.map(\.text), ["Styled entry text here.", "Reply from the other side."])
        XCTAssertEqual(parsedStyled.utterances.first?.start, 3)
        XCTAssertEqual(parsedStyled.utterances.first?.end, 7)
    }

    func testParseMeetingV2RecordedAtFallbackAndMetadataSidecar() throws {
        let captureID = "5E9A0000-0000-0000-0000-0000000000E3"
        let markdown = """
        ---
        title: "Quick notes"
        capture_id: "\(captureID)"
        capture_type: meeting
        format_version: 2
        transcript_style: styled
        recorded_at: 2026-11-26T19:58:41-06:00
        duration: "8:34"
        speakers:
          - id: "1"
            channel: system
            db_id: "22222222-2222-2222-2222-222222222222"
            name: "José Ñoño 🎤"
            confidence: high
        ---
        ## Transcript

        [00:00] **You:** Café au lait, naïve façade.

        [00:04] **José Ñoño 🎤:** Emoji 🎤 survives v2 parsing.
        """
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CaptureMarkdownParserTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir.appendingPathComponent(".meta", isDirectory: true), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let markdownURL = tempDir.appendingPathComponent("2026-11-26 Quick notes.md")
        try markdown.write(to: markdownURL, atomically: true, encoding: .utf8)
        try """
        {"schema_version": 1, "capture_id": "\(captureID)", "frontmatter": {
          "transcription_engine": "parakeet_local",
          "diarization_engine": "nemotron_offline",
          "sources": ["mic", "system_audio"]
        }}
        """.write(to: tempDir.appendingPathComponent(".meta/\(captureID).json"), atomically: true, encoding: .utf8)

        let sidecar = CaptureMeetingMetadataSidecar.values(forMeetingAt: markdownURL, content: markdown)
        XCTAssertEqual(sidecar["sources"], "mic, system_audio")

        let parsed = try XCTUnwrap(CaptureMarkdownParser.parseMeeting(from: markdown, metadataSidecar: sidecar))
        XCTAssertEqual(parsed.formatVersion, 2)
        XCTAssertEqual(parsed.datetime, "2026-11-26T19:58:41")
        XCTAssertEqual(parsed.sttEngine, "parakeet_local")
        XCTAssertEqual(parsed.diarizationEngine, "nemotron_offline")
        XCTAssertEqual(parsed.speakers.first(where: { $0.id == "system_1" })?.name, "José Ñoño 🎤")
        XCTAssertEqual(CaptureMarkdownParser.parseMeeting(from: markdown)?.sttEngine, "unknown")
    }

    // MARK: - Channel-Scoped Duplicate & Fallback Speakers

    func testChannelScopedAmbiguousAndLegacySpeakerMetadata() throws {
        // Same display name across mic and system keeps each channel's persistent ID.
        let crossChannel = """
        ---
        capture_type: meeting
        date: 2026-06-12
        time: 10:00:00
        speakers:
          - id: "0"
            channel: mic
            db_id: "11111111-1111-1111-1111-111111111111"
            name: "Justin"
            confidence: manual
          - id: "1"
            channel: system
            db_id: "22222222-2222-2222-2222-222222222222"
            name: "Justin"
            confidence: high
        ---
        ## Full Transcript

        [00:00] [Mic/Justin] Local speaker.

        [00:02] [System/Justin] Remote speaker.
        """
        let parsedCross = try XCTUnwrap(CaptureMarkdownParser.parseMeeting(from: crossChannel))
        XCTAssertEqual(parsedCross.utterances.map(\.speakerId), ["mic_0", "system_1"])
        XCTAssertEqual(parsedCross.speakers.first(where: { $0.id == "mic_0" })?.persistentSpeakerId, "11111111-1111-1111-1111-111111111111")
        XCTAssertEqual(parsedCross.speakers.first(where: { $0.id == "system_1" })?.persistentSpeakerId, "22222222-2222-2222-2222-222222222222")

        // Ambiguous duplicate names on the same channel do not attach arbitrary metadata.
        let ambiguous = """
        ---
        capture_type: meeting
        date: 2026-06-12
        time: 10:03:00
        speakers:
          - id: "0"
            channel: system
            db_id: "AAA"
            name: "Alex"
            confidence: high
          - id: "1"
            channel: system
            db_id: "BBB"
            name: "Alex"
            confidence: medium
        ---
        ## Full Transcript

        [00:00] [System/Alex] Shared name one.

        [00:02] [System/Alex] Shared name two.
        """
        let parsedAmb = try XCTUnwrap(CaptureMarkdownParser.parseMeeting(from: ambiguous))
        XCTAssertEqual(parsedAmb.utterances.map(\.speakerId), ["system_2", "system_2"])
        let alex = try XCTUnwrap(parsedAmb.speakers.first(where: { $0.id == "system_2" }))
        XCTAssertNil(alex.persistentSpeakerId)
        XCTAssertNil(alex.confidence)

        // Legacy channelless metadata binds to system only and never collides with mic fallback IDs.
        let channelless = """
        ---
        capture_type: meeting
        date: 2026-06-12
        time: 10:10:00
        speakers:
          - id: "0"
            db_id: "22222222-2222-2222-2222-222222222222"
            name: "Justin"
            confidence: high
        ---
        ## Full Transcript

        [00:00] [Mic/Guest] Unmatched local.

        [00:02] [Mic/Justin] Local same name.

        [00:04] [System/Justin] Remote legacy owner.
        """
        let parsedLegacy = try XCTUnwrap(CaptureMarkdownParser.parseMeeting(from: channelless))
        XCTAssertEqual(parsedLegacy.utterances.map(\.speakerId), ["mic_0", "mic_1", "system_0"])
        XCTAssertNil(parsedLegacy.speakers.first(where: { $0.id == "mic_1" })?.persistentSpeakerId)
        XCTAssertEqual(parsedLegacy.speakers.first(where: { $0.id == "system_0" })?.persistentSpeakerId, "22222222-2222-2222-2222-222222222222")
    }

    // MARK: - Malformed Frontmatter, Rows, Durations & Size Limits

    func testDegenerateFrontmatterMalformedRowsAndOverflowingDurations() throws {
        for content in ["---\n---\n", "---\n---\n---\n", "---\n---\n---\n\n# Body\n"] {
            XCTAssertNil(CaptureMarkdown.extractTitle(from: content))
        }
        XCTAssertEqual(CaptureMarkdownParser.parseMeeting(from: "---\n---\n---\n")?.utterances.count, 0)
        XCTAssertNil(CaptureMarkdownParser.parseMeeting(from: "---\n---\n"))
        XCTAssertNil(CaptureMarkdownParser.parseMeeting(from: "not markdown at all"))

        let unterminated = "---\ndate: 2026-04-18\ntime: 09:15:00\n\nno closing fence"
        XCTAssertNil(CaptureMarkdownParser.parseFrontmatter(from: unterminated))
        XCTAssertNil(CaptureMarkdownParser.parseMeeting(from: unterminated))
        XCTAssertNil(CaptureMarkdown.extractTitle(from: unterminated))

        let brokenLegacy = "---\ncapture_type: meeting\ndate: 2026-04-18\ntime: 09:15:00\n---\n## Full Transcript\n\n[00:00]\n[00:01]x\n[00:02] [\n[00:03] [Mic/You] Still works.\n"
        XCTAssertEqual(CaptureMarkdownParser.parseMeeting(from: brokenLegacy)?.utterances.map(\.text), ["Still works."])

        let brokenStyled = "---\ncapture_type: meeting\ndate: 2026-04-18\ntime: 09:15:00\n---\n## Transcript\n\n**00:03 [Mic/You**\nMissing bracket.\n\n**00:07 [System/Alex]**\nStill parses.\n"
        XCTAssertEqual(CaptureMarkdownParser.parseMeeting(from: brokenStyled)?.utterances.map(\.text), ["Still parses."])

        for duration in ["1:bad", "-1:02", "200000000000000000:00", "200000000000000000:0:0", "9223372036854775807"] {
            let md = "---\ndate: 2026-04-18\ntime: 09:15:00\nduration: \"\(duration)\"\n---\n## Full Transcript\n\n[00:03] [Mic/You] Ok.\n"
            XCTAssertEqual(CaptureMarkdownParser.parseMeeting(from: md)?.durationSeconds, 0, duration)
        }
    }

    func testCaptureMarkdownClassifiesAndRefusesOversizedFiles() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CaptureMarkdownLimits-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let oversized = tempDir.appendingPathComponent("Oversized.md")
        try Data().write(to: oversized)
        let handle = try FileHandle(forWritingTo: oversized)
        defer { try? handle.close() }
        handle.write(Data("---\ntitle: Too Large\n---\n".utf8))
        handle.truncateFile(atOffset: UInt64(CaptureFileLimits.maxTranscriptBytes + 1))

        XCTAssertNil(CaptureMarkdown.readBoundedContents(of: oversized))
        XCTAssertFalse(CaptureMarkdown.looksLikeCaptureMarkdown(oversized))
        XCTAssertFalse(CaptureMarkdown.directoryHasCaptureMarkdownFiles(tempDir))

        let notes = tempDir.appendingPathComponent("NOTES.md")
        try "# Notes".write(to: notes, atomically: true, encoding: .utf8)
        XCTAssertFalse(CaptureMarkdown.looksLikeCaptureMarkdown(notes))

        let largeFrontmatter = tempDir.appendingPathComponent("Call_large_frontmatter.md")
        try "---\nnotes: \(String(repeating: "x", count: 96 * 1024))\n---\n\nbody"
            .write(to: largeFrontmatter, atomically: true, encoding: .utf8)
        XCTAssertTrue(CaptureMarkdown.looksLikeCaptureMarkdown(largeFrontmatter))
        XCTAssertTrue(CaptureMarkdown.directoryHasCaptureMarkdownFiles(tempDir))
    }

    // MARK: - Dictation Day Files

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
        Audio: `audio/8c1f3a52-6a1e-4c55-9f0b-2d3b1c4e5f60.m4a`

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
        XCTAssertNil(parsed.entries.first?.audioRelativePath)
        XCTAssertEqual(parsed.entries.last?.audioRelativePath, "audio/8c1f3a52-6a1e-4c55-9f0b-2d3b1c4e5f60.m4a")
        XCTAssertEqual(parsed.entries.last?.text, "Remember to send the recap before dinner")
        XCTAssertEqual(parsed.wordCount, 14)
        XCTAssertNil(CaptureMarkdownParser.parseDictationDay(from: "# No frontmatter", markdownURL: url))
    }
}
