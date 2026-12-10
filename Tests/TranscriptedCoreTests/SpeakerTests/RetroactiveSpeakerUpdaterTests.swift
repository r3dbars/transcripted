import Foundation
import XCTest
@testable import TranscriptedCore

@available(macOS 14.0, *)
final class RetroactiveSpeakerUpdaterTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUpWithError() throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RetroactiveSpeakerUpdaterTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        tempDirectory = nil
    }

    func testDeferredSpeakerBatchRestoresTranscriptsWhenIdentityPersistenceFails() throws {
        enum ExpectedFailure: Error {
            case persistence
        }

        let speakerId = UUID()
        let firstURL = tempDirectory.appendingPathComponent("first-persistence-failure.md")
        let secondURL = tempDirectory.appendingPathComponent("second-persistence-failure.md")
        let firstOriginal = pendingSystemMarkdown(
            speakerId: speakerId,
            diarizerSpeakerId: "1",
            speakerName: "Speaker 1",
            sample: "first call"
        )
        let secondOriginal = pendingSystemMarkdown(
            speakerId: speakerId,
            diarizerSpeakerId: "2",
            speakerName: "Speaker 2",
            sample: "second call"
        )
        try firstOriginal.write(to: firstURL, atomically: true, encoding: .utf8)
        try secondOriginal.write(to: secondURL, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(
            try TranscriptSaver.updateDeferredSpeakerNames(
                [
                    .init(
                        transcriptURL: firstURL,
                        dbId: speakerId,
                        diarizerSpeakerId: "1",
                        channel: .system
                    ),
                    .init(
                        transcriptURL: secondURL,
                        dbId: speakerId,
                        diarizerSpeakerId: "2",
                        channel: .system
                    )
                ],
                newName: "Taylor",
                persistIdentity: { throw ExpectedFailure.persistence }
            )
        ) { error in
            XCTAssertNotNil(error as? ExpectedFailure)
        }
        XCTAssertEqual(try String(contentsOf: firstURL, encoding: .utf8), firstOriginal)
        XCTAssertEqual(try String(contentsOf: secondURL, encoding: .utf8), secondOriginal)
    }

    func testRepeatedSpeakerReviewAfterRenamePreservesCaptureIdentityAndRecordingDate() throws {
        let transcriptId = UUID()
        let speakerId = UUID()
        let originalURL = tempDirectory.appendingPathComponent("Original meeting.md")
        let renamedURL = tempDirectory.appendingPathComponent("Renamed meeting.md")
        let speakers = [MarkdownSpeaker(id: "1", persistentSpeakerId: speakerId,
            name: "Speaker 1", confidence: "unknown", source: "db_pending")]
        let utterances = [MarkdownUtterance(timestamp: "00:01", source: "System",
            label: "Speaker 1", text: "Keep the original meeting date.")]
        let original = sampleTranscript(
            transcriptId: transcriptId, speakers: speakers, utterances: utterances,
            breakdownEntries: [BreakdownEntry(name: "Speaker 1", utterances: 1,
                wordCount: 6, duration: "00:03")]
        ).replacingOccurrences(of: "transcript_id:", with: "capture_id: \"\(transcriptId.uuidString)\"\ncapture_type: meeting\ntranscript_id:")
        try original.write(to: originalURL, atomically: true, encoding: .utf8)
        let result = sampleTranscriptionResult(speakers: speakers, utterances: utterances)
        let updates = [SpeakerNameUpdate(persistentSpeakerId: speakerId,
            diarizerSpeakerId: "1", newName: "Sadie", previousName: "Speaker 1", action: .named)]

        XCTAssertTrue(TranscriptSaver.updateSpeakerNames(
            transcriptURL: originalURL, updates: updates, transcriptionResult: result))
        let firstSave = try String(contentsOf: originalURL, encoding: .utf8)
        try FileManager.default.moveItem(at: originalURL, to: renamedURL)

        // Replay the original review payload after a disk rename/rescan. A
        // second label save must not create a new meeting or stamp today's date.
        XCTAssertTrue(TranscriptSaver.updateSpeakerNames(
            transcriptURL: renamedURL, updates: updates, transcriptionResult: result))
        let secondSave = try String(contentsOf: renamedURL, encoding: .utf8)
        XCTAssertEqual(secondSave, firstSave, "Repeating the same review must be byte-idempotent")
        let values = try XCTUnwrap(TranscriptFrontmatter.document(in: secondSave)?.values)
        XCTAssertEqual(values["capture_id"], transcriptId.uuidString)
        XCTAssertEqual(values["transcript_id"], transcriptId.uuidString)
        XCTAssertEqual(values["date"], "2026-04-10")
        XCTAssertEqual(values["time"], "15:01:23")
        let meetings = try FileManager.default.contentsOfDirectory(at: tempDirectory,
            includingPropertiesForKeys: nil).filter { $0.pathExtension == "md" }
        // macOS may enumerate /var scratch paths using their /private/var
        // spelling. Compare the same physical paths, retaining the exact
        // single-file assertion rather than treating that alias as a duplicate.
        XCTAssertEqual(meetings.map { $0.resolvingSymlinksInPath() },
            [renamedURL.resolvingSymlinksInPath()], "Review must update the single original capture")
    }

    func testUpdateSpeakerNamesOnlyRewritesTargetSpeakerLinesWhenNamesCollide() throws {
        let transcriptId = UUID()
        let firstPersistentId = UUID()
        let secondPersistentId = UUID()
        let correctedPersistentId = UUID()
        let transcriptURL = tempDirectory.appendingPathComponent("Meeting with Milo Vasquez.md")
        let speakers = [
            MarkdownSpeaker(
                id: "1",
                persistentSpeakerId: firstPersistentId,
                name: "Milo Vasquez",
                confidence: "medium",
                source: "db_pending"
            ),
            MarkdownSpeaker(
                id: "2",
                persistentSpeakerId: secondPersistentId,
                name: "Milo Vasquez",
                confidence: "medium",
                source: "db_pending"
            )
        ]
        let utterances = [
            MarkdownUtterance(
                timestamp: "00:01",
                source: "System",
                label: "Milo Vasquez",
                text: "Sadie is actually joining today.",
                diarizerSpeakerId: 1,
                speakingSeconds: 3.0
            ),
            MarkdownUtterance(
                timestamp: "00:05",
                source: "System",
                label: "Milo Vasquez",
                text: "Milo Vasquez is still the label on this other speaker.",
                diarizerSpeakerId: 2,
                speakingSeconds: 4.0
            )
        ]

        try sampleTranscript(
            transcriptId: transcriptId,
            speakers: speakers,
            utterances: utterances,
            breakdownEntries: [
                BreakdownEntry(name: "Milo Vasquez", utterances: 1, wordCount: 5, duration: "00:03"),
                BreakdownEntry(name: "Milo Vasquez", utterances: 1, wordCount: 7, duration: "00:04")
            ]
        ).write(to: transcriptURL, atomically: true, encoding: .utf8)
        let transcriptionResult = sampleTranscriptionResult(speakers: speakers, utterances: utterances)

        let didUpdate = TranscriptSaver.updateSpeakerNames(
            transcriptURL: transcriptURL,
            updates: [
                SpeakerNameUpdate(
                    persistentSpeakerId: firstPersistentId,
                    diarizerSpeakerId: "1",
                    newName: "Sadie Greene",
                    previousName: "Milo Vasquez",
                    action: .corrected,
                    resolvedPersistentSpeakerId: correctedPersistentId
                )
            ],
            transcriptionResult: transcriptionResult
        )

        XCTAssertTrue(didUpdate)

        let updatedMarkdown = try String(contentsOf: transcriptURL, encoding: .utf8)
        XCTAssertTrue(updatedMarkdown.contains(#"  - id: "1""#))
        XCTAssertTrue(updatedMarkdown.contains(#"    db_id: "\#(correctedPersistentId.uuidString)""#))
        XCTAssertTrue(updatedMarkdown.contains("[00:01] [System/Sadie Greene] Sadie is actually joining today."))
        XCTAssertTrue(updatedMarkdown.contains("[00:05] [System/Milo Vasquez] Milo Vasquez is still the label on this other speaker."))
        XCTAssertTrue(updatedMarkdown.contains("- **Sadie Greene:** 1 utterances, ~5 words, 00:03"))
        XCTAssertTrue(updatedMarkdown.contains("- **Milo Vasquez:** 1 utterances, ~10 words, 00:04"))
    }

    private struct MarkdownSpeaker {
        let id: String
        let persistentSpeakerId: UUID
        let name: String
        let confidence: String
        let source: String
    }

    private struct MarkdownUtterance {
        let timestamp: String
        let source: String
        let label: String
        let text: String
        let diarizerSpeakerId: Int?
        let speakingSeconds: Double

        init(
            timestamp: String,
            source: String,
            label: String,
            text: String,
            diarizerSpeakerId: Int? = nil,
            speakingSeconds: Double = 3.0
        ) {
            self.timestamp = timestamp
            self.source = source
            self.label = label
            self.text = text
            self.diarizerSpeakerId = diarizerSpeakerId
            self.speakingSeconds = speakingSeconds
        }
    }

    private struct BreakdownEntry {
        let name: String
        let utterances: Int
        let wordCount: Int
        let duration: String
    }

    private func pendingSystemMarkdown(
        speakerId: UUID,
        diarizerSpeakerId: String,
        speakerName: String,
        sample: String
    ) -> String {
        """
        ---
        speakers:
          - id: "\(diarizerSpeakerId)"
            channel: system
            db_id: "\(speakerId.uuidString)"
            name: "\(speakerName)"
            confidence: unknown
            source: db_pending
        ---

        #### Remote Speaker Breakdown

        - **\(speakerName):** 1 utterances, ~2 words, 00:01

        ---

        [00:00] [System/\(speakerName)] \(sample)
        """
    }

    private func sampleTranscript(
        transcriptId: UUID,
        speakers: [MarkdownSpeaker],
        utterances: [MarkdownUtterance],
        breakdownEntries: [BreakdownEntry],
        title: String = "Meeting Recording - Apr 10, 2026 at 3:01 PM",
        duration: String = "1:30",
        totalWords: Int = 5
    ) -> String {
        let speakersYAML = speakers.map { speaker in
            """
              - id: "\(speaker.id)"
                db_id: "\(speaker.persistentSpeakerId.uuidString)"
                name: "\(speaker.name)"
                confidence: \(speaker.confidence)
                source: \(speaker.source)
            """
        }.joined(separator: "\n")
        let transcriptBody = utterances.map { utterance in
            "[\(utterance.timestamp)] [\(utterance.source)/\(utterance.label)] \(utterance.text)"
        }.joined(separator: "\n\n")
        let breakdownBody = breakdownEntries.map { entry in
            "- **\(entry.name):** \(entry.utterances) utterances, ~\(entry.wordCount) words, \(entry.duration)"
        }.joined(separator: "\n")

        return """
        ---
        transcript_id: "\(transcriptId.uuidString)"
        date: 2026-04-10
        time: 15:01:23
        duration: "\(duration)"
        processing_time: "3.0s"
        transcription_engine: parakeet_local
        diarization_engine: pyannote_offline
        sources: [mic, system_audio]
        mic_utterances: 0
        system_utterances: \(utterances.count)
        mic_speakers: 0
        system_speakers: \(speakers.count)
        total_word_count: \(totalWords)
        speakers:
        \(speakersYAML)
        ---

        # \(title)

        **Duration:** \(duration) | **Words:** \(totalWords) | **Utterances:** \(utterances.count)

        ---

        ## Channel & Speaker Analytics

        ### Microphone (You)
        - **Utterances:** 0
        - **Words:** ~0
        - **Speaking Time:** 00:00

        ### Meeting Audio (Remote Participants)
        - **Utterances:** \(utterances.count)
        - **Words:** ~\(totalWords)
        - **Speaking Time:** 00:12
        - **Speakers Detected:** \(speakers.count)

        #### Remote Speaker Breakdown

        \(breakdownBody)

        ---

        ## Full Transcript

        \(transcriptBody)

        ---

        *Generated by Transcripted with Parakeet + PyAnnote (local) | Duration: \(duration) | \(totalWords) words | \(speakers.count) speakers*
        """
    }

    private func sampleTranscriptionResult(
        speakers: [MarkdownSpeaker],
        utterances: [MarkdownUtterance],
        duration: TimeInterval = 90
    ) -> TranscriptionResult {
        let speakersById = Dictionary(uniqueKeysWithValues: speakers.compactMap { speaker in
            Int(speaker.id).map { ($0, speaker) }
        })
        let speakersByName = Dictionary(grouping: speakers) { normalizeSpeakerLabel($0.name) }

        let mappedUtterances = utterances.map { utterance -> TranscriptionUtterance in
            let channel = utterance.source.caseInsensitiveCompare("Mic") == .orderedSame ? 0 : 1
            let speakerId = utterance.diarizerSpeakerId
                ?? resolvedSpeakerId(
                    for: utterance,
                    channel: channel,
                    speakersByName: speakersByName
                )
            let persistentSpeakerId = speakersById[speakerId]?.persistentSpeakerId
            let start = timestampSeconds(for: utterance.timestamp)

            return TranscriptionUtterance(
                start: start,
                end: start + utterance.speakingSeconds,
                channel: channel,
                speakerId: speakerId,
                persistentSpeakerId: persistentSpeakerId,
                matchSimilarity: nil,
                transcript: utterance.text
            )
        }

        return TranscriptionResult(
            micUtterances: mappedUtterances.filter { $0.channel == 0 },
            systemUtterances: mappedUtterances.filter { $0.channel == 1 },
            duration: duration,
            processingTime: 3.0
        )
    }

    private func resolvedSpeakerId(
        for utterance: MarkdownUtterance,
        channel: Int,
        speakersByName: [String: [MarkdownSpeaker]]
    ) -> Int {
        if let parsedId = Int(utterance.label.replacingOccurrences(of: "Speaker ", with: "")) {
            return parsedId
        }

        let normalizedLabel = normalizeSpeakerLabel(utterance.label)
        if let match = speakersByName[normalizedLabel], match.count == 1, let id = Int(match[0].id) {
            return id
        }

        return channel == 0 ? 0 : 1
    }

    private func normalizeSpeakerLabel(_ value: String) -> String {
        value
            .replacingOccurrences(of: "[[", with: "")
            .replacingOccurrences(of: "]]", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func timestampSeconds(for timestamp: String) -> Double {
        let parts = timestamp.split(separator: ":").compactMap { Double($0) }
        guard parts.count == 2 else { return 0 }
        return (parts[0] * 60) + parts[1]
    }
}
