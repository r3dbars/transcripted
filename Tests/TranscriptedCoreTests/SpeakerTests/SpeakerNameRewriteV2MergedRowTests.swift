import Foundation
import XCTest
@testable import TranscriptedCore

/// Promise: naming a voice in a `format_version: 2` meeting relabels exactly
/// that voice's rows, even when a merged row hides a later utterance that
/// starts in the same second as the next speaker's row. When nothing in the
/// file can tell two voices' rows apart, the save fails and the file is left
/// untouched instead of getting a guessed name.
@available(macOS 14.0, *)
final class SpeakerNameRewriteV2MergedRowTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUpWithError() throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpeakerNameRewriteV2MergedRowTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        tempDirectory = nil
    }

    // MARK: - Same-second boundary after a merged row

    /// Speaker 1 at 10.2 s and 12.1 s (one merged `[00:10]` row), Speaker 2 at
    /// 12.5 s (`[00:12]` row), Speaker 3 alone at 30 s.
    private func boundaryCase() -> (markdown: String, result: TranscriptionResult) {
        let markdown = v2Markdown(
            rows: [
                row("1", .system, "Speaker 1"),
                row("2", .system, "Speaker 2"),
                row("3", .system, "Speaker 3"),
            ],
            body: [
                "[00:10] **Speaker 1:** Morning, everyone. Quick one first.",
                "[00:12] **Speaker 2:** Sure, go on.",
                "[00:30] **Speaker 3:** I'll take notes.",
            ]
        )
        let result = makeResult([
            utterance(10.2, .system, 1, "Morning, everyone."),
            utterance(12.1, .system, 1, "Quick one first."),
            utterance(12.5, .system, 2, "Sure, go on."),
            utterance(30.0, .system, 3, "I'll take notes."),
        ])
        return (markdown, result)
    }

    func testNamingTheMergedVoiceRelabelsOnlyItsRow() throws {
        let fixture = boundaryCase()
        let url = try write(fixture.markdown)

        XCTAssertTrue(TranscriptSaver.updateSpeakerNames(
            transcriptURL: url,
            updates: [update(.system, "1", "Dana")],
            transcriptionResult: fixture.result
        ))

        let updated = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(updated.contains("[00:10] **Dana:** Morning, everyone. Quick one first."), updated)
        XCTAssertTrue(updated.contains("[00:12] **Speaker 2:** Sure, go on."), updated)
        XCTAssertTrue(updated.contains("[00:30] **Speaker 3:** I'll take notes."), updated)
    }

    func testNamingTheNextVoiceRelabelsOnlyItsRow() throws {
        let fixture = boundaryCase()
        let url = try write(fixture.markdown)

        XCTAssertTrue(TranscriptSaver.updateSpeakerNames(
            transcriptURL: url,
            updates: [update(.system, "2", "Dana")],
            transcriptionResult: fixture.result
        ))

        let updated = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(updated.contains("[00:10] **Speaker 1:** Morning, everyone. Quick one first."), updated)
        XCTAssertTrue(updated.contains("[00:12] **Dana:** Sure, go on."), updated)
        XCTAssertTrue(updated.contains("[00:30] **Speaker 3:** I'll take notes."), updated)
    }

    func testNamingBothVoicesAtTheBoundaryRelabelsEachRow() throws {
        let fixture = boundaryCase()
        let url = try write(fixture.markdown)

        XCTAssertTrue(TranscriptSaver.updateSpeakerNames(
            transcriptURL: url,
            updates: [update(.system, "1", "Dana"), update(.system, "2", "Morgan")],
            transcriptionResult: fixture.result
        ))

        let updated = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(updated.contains("[00:10] **Dana:** Morning, everyone. Quick one first."), updated)
        XCTAssertTrue(updated.contains("[00:12] **Morgan:** Sure, go on."), updated)
    }

    func testNamingAVoiceElsewhereIsNotBlockedByTheBoundaryPair() throws {
        let fixture = boundaryCase()
        let url = try write(fixture.markdown)

        XCTAssertTrue(TranscriptSaver.updateSpeakerNames(
            transcriptURL: url,
            updates: [update(.system, "3", "Dana")],
            transcriptionResult: fixture.result
        ))

        let updated = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(updated.contains("[00:10] **Speaker 1:** Morning, everyone. Quick one first."), updated)
        XCTAssertTrue(updated.contains("[00:12] **Speaker 2:** Sure, go on."), updated)
        XCTAssertTrue(updated.contains("[00:30] **Dana:** I'll take notes."), updated)
    }

    // MARK: - No label-count guessing on v2 files

    /// A row whose time matches no utterance (a hand edit) defeats the
    /// row-by-row walk. On a v2 file a label count can't prove whose words a
    /// row holds, so the save fails and the file is left alone.
    func testUnalignableV2FileFailsClosedInsteadOfCountingLabels() throws {
        let original = v2Markdown(
            rows: [
                row("1", .system, "Speaker 1"),
                row("2", .system, "Speaker 2"),
            ],
            body: [
                "[00:10] **Speaker 1:** Morning, everyone. Quick one first.",
                "[00:41] **Speaker 2:** Sure, go on.",
            ]
        )
        let url = try write(original)
        let result = makeResult([
            utterance(10.2, .system, 1, "Morning, everyone."),
            utterance(12.1, .system, 1, "Quick one first."),
            utterance(40.0, .system, 2, "Sure, go on."),
        ])

        XCTAssertFalse(TranscriptSaver.updateSpeakerNames(
            transcriptURL: url,
            updates: [update(.system, "1", "Dana")],
            transcriptionResult: result
        ))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), original)
    }

    // MARK: - Frontmatter/body drift

    /// What the app leaves behind when a Settings rename hits a shared name:
    /// the second call voice's frontmatter row says Jordan but its body row
    /// still says Riley, the first voice's name. Naming the first voice must
    /// not put the new name on the second voice's words.
    private func driftedMarkdown(secondRowTimestamp: String) -> String {
        v2Markdown(
            rows: [
                row("1", .system, "Riley"),
                row("2", .system, "Jordan"),
            ],
            body: [
                "[00:10] **Riley:** Morning, everyone. Quick one first.",
                "[\(secondRowTimestamp)] **Riley:** Sure, go on.",
            ]
        )
    }

    private func driftedResult() -> TranscriptionResult {
        makeResult([
            utterance(10.2, .system, 1, "Morning, everyone."),
            utterance(12.1, .system, 1, "Quick one first."),
            utterance(12.5, .system, 2, "Sure, go on."),
        ])
    }

    func testDriftedLabelFailsClosedWhenRowsAlignByTime() throws {
        let original = driftedMarkdown(secondRowTimestamp: "00:12")
        let url = try write(original)

        XCTAssertFalse(TranscriptSaver.updateSpeakerNames(
            transcriptURL: url,
            updates: [update(.system, "1", "Morgan")],
            transcriptionResult: driftedResult()
        ))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), original)
    }

    /// Same drift, but the second row's time matches nothing, so only the
    /// label-count fallback could act. It must not.
    func testDriftedLabelFailsClosedWhenOnlyTheLabelCountMatches() throws {
        let original = driftedMarkdown(secondRowTimestamp: "00:13")
        let url = try write(original)

        XCTAssertFalse(TranscriptSaver.updateSpeakerNames(
            transcriptURL: url,
            updates: [update(.system, "1", "Morgan")],
            transcriptionResult: driftedResult()
        ))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), original)
    }

    // MARK: - Mic voice without a frontmatter row ("You")

    func testNamingTheRowlessMicVoiceRelabelsItsYouRow() throws {
        let url = try write(v2Markdown(
            rows: [row("1", .system, "Speaker 1")],
            body: [
                "[00:00] **You:** Thanks for joining. Let's start.",
                "[00:04] **Speaker 1:** Happy to help.",
            ]
        ))
        let result = makeResult([
            utterance(0.0, .mic, 0, "Thanks for joining."),
            utterance(2.0, .mic, 0, "Let's start."),
            utterance(4.0, .system, 1, "Happy to help."),
        ])

        XCTAssertTrue(TranscriptSaver.updateSpeakerNames(
            transcriptURL: url,
            updates: [update(.mic, "0", "Alex"), update(.system, "1", "Jordan")],
            transcriptionResult: result
        ))

        let updated = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(updated.contains("[00:00] **Mic/Alex:** Thanks for joining. Let's start."), updated)
        XCTAssertTrue(updated.contains("[00:04] **Jordan:** Happy to help."), updated)
    }

    /// The rowless mic voice ("You") has a merged utterance in the same
    /// second as a room guest's row. Naming the guest relabels only the
    /// guest's row.
    func testNamingARoomGuestLeavesTheYouRowAlone() throws {
        let url = try write(v2Markdown(
            rows: [row("1", .mic, "Speaker 1")],
            body: [
                "[00:10] **You:** So, about the budget. Right.",
                "[00:12] **Speaker 1:** I have the numbers.",
            ]
        ))
        let result = makeResult([
            utterance(10.2, .mic, 0, "So, about the budget."),
            utterance(12.1, .mic, 0, "Right."),
            utterance(12.5, .mic, 1, "I have the numbers."),
        ])

        XCTAssertTrue(TranscriptSaver.updateSpeakerNames(
            transcriptURL: url,
            updates: [update(.mic, "1", "Dana")],
            transcriptionResult: result
        ))

        let updated = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(updated.contains("[00:10] **You:** So, about the budget. Right."), updated)
        XCTAssertTrue(updated.contains("[00:12] **Dana:** I have the numbers."), updated)
    }

    // MARK: - v1 files keep the v1 rules

    /// A v1 styled file with a `[00:50] **Note:** ...` line in its summary is
    /// still v1: when the timed walk can't align (one row's time is off), the
    /// exact-count label fallback still renames the voice whose label count
    /// matches its utterances.
    func testV1FileWithANoteLineKeepsTheExactCountFallback() throws {
        let url = try write("""
        ---
        title: "Planning sync"
        capture_id: "5E9A0000-0000-0000-0000-0000000000CE"
        capture_type: meeting
        format_version: 1
        transcript_style: styled
        date: 2026-04-07
        time: 09:14:00
        duration: "0:45"
        speakers:
          - id: "1"
            channel: system
            name: "Speaker 1"
            confidence: unknown
            source: db_pending
          - id: "2"
            channel: system
            name: "Speaker 2"
            confidence: unknown
            source: db_pending
        ---

        # Planning sync

        ## Summary

        [00:50] **Note:** check pricing before Friday.

        ## Transcript

        **00:04**  [System/Speaker 1]
        Happy to help.

        **00:21**  [System/Speaker 2]
        I have a question.

        **00:30**  [System/Speaker 1]
        Go ahead.

        """)
        let result = makeResult([
            utterance(4.0, .system, 1, "Happy to help."),
            utterance(20.0, .system, 2, "I have a question."),
            utterance(30.0, .system, 1, "Go ahead."),
        ])

        XCTAssertTrue(TranscriptSaver.updateSpeakerNames(
            transcriptURL: url,
            updates: [update(.system, "1", "Dana")],
            transcriptionResult: result
        ))

        let updated = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(updated.contains("**00:04**  [System/Dana]\nHappy to help."), updated)
        XCTAssertTrue(updated.contains("**00:30**  [System/Dana]\nGo ahead."), updated)
        XCTAssertTrue(updated.contains("**00:21**  [System/Speaker 2]\nI have a question."), updated)
        XCTAssertTrue(updated.contains("[00:50] **Note:** check pricing before Friday."), updated)
    }

    // MARK: - Fail closed

    /// Two different voices carry the same label on the same channel, and the
    /// `[00:12]` row could hold either one's utterance. Nothing in the file
    /// says whose it is, so the save must refuse rather than guess.
    func testIndistinguishableRowsFailClosedAndLeaveTheFileAlone() throws {
        let original = v2Markdown(
            rows: [
                row("1", .system, "Riley"),
                row("2", .system, "Riley"),
            ],
            body: [
                "[00:10] **Riley:** Morning, everyone. Quick one first.",
                "[00:12] **Riley:** Sure, go on.",
            ]
        )
        let url = try write(original)
        let result = makeResult([
            utterance(10.2, .system, 1, "Morning, everyone."),
            utterance(12.1, .system, 1, "Quick one first."),
            utterance(12.5, .system, 2, "Sure, go on."),
        ])

        XCTAssertFalse(TranscriptSaver.updateSpeakerNames(
            transcriptURL: url,
            updates: [update(.system, "1", "Morgan")],
            transcriptionResult: result
        ))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), original)
    }

    // MARK: - Channels stay independent

    func testMicAndSystemRowsInTheSameSecondStayIndependent() throws {
        let url = try write(v2Markdown(
            rows: [row("1", .system, "Speaker 1")],
            body: [
                "[00:10] **You:** Can you hear me?",
                "[00:10] **Speaker 1:** Yes, loud and clear. Go ahead.",
            ]
        ))
        let result = makeResult([
            utterance(10.3, .mic, 0, "Can you hear me?"),
            utterance(10.5, .system, 1, "Yes, loud and clear."),
            utterance(13.0, .system, 1, "Go ahead."),
        ])

        XCTAssertTrue(TranscriptSaver.updateSpeakerNames(
            transcriptURL: url,
            updates: [update(.system, "1", "Dana")],
            transcriptionResult: result
        ))

        let updated = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(updated.contains("[00:10] **You:** Can you hear me?"), updated)
        XCTAssertTrue(updated.contains("[00:10] **Dana:** Yes, loud and clear. Go ahead."), updated)
    }

    // MARK: - Fixtures

    private struct FrontmatterRow {
        let id: String
        let channel: UtteranceChannel
        let name: String
    }

    private func row(_ id: String, _ channel: UtteranceChannel, _ name: String) -> FrontmatterRow {
        FrontmatterRow(id: id, channel: channel, name: name)
    }

    private func v2Markdown(rows: [FrontmatterRow], body: [String]) -> String {
        let speakerRows = rows.map { row in
            """
              - id: "\(row.id)"
                channel: \(row.channel.rawValue)
                db_id: "\(dbId(for: row).uuidString)"
                name: "\(row.name)"
                confidence: unknown
                source: db_pending
            """
        }.joined(separator: "\n")
        return """
        ---
        title: "Planning sync"
        capture_id: "5E9A0000-0000-0000-0000-0000000000CD"
        capture_type: meeting
        format_version: 2
        transcript_style: styled
        date: 2026-04-07
        time: 09:14:00
        duration: "0:45"
        total_word_count: 20
        speakers:
        \(speakerRows)
        ---

        # Planning sync

        ## Transcript

        \(body.joined(separator: "\n\n"))

        """
    }

    private func dbId(for row: FrontmatterRow) -> UUID {
        let digit = row.channel == .mic ? "A" : "B"
        let suffix = String(repeating: "0", count: 11) + (row.id.last.map(String.init) ?? "0")
        return UUID(uuidString: "\(digit)0000000-0000-0000-0000-\(suffix)")!
    }

    private func makeResult(_ utterances: [TranscriptionUtterance]) -> TranscriptionResult {
        TranscriptionResult(
            micUtterances: utterances.filter { $0.channel == 0 },
            systemUtterances: utterances.filter { $0.channel == 1 },
            duration: 45,
            processingTime: 1
        )
    }

    private func utterance(
        _ start: Double,
        _ channel: UtteranceChannel,
        _ speakerId: Int,
        _ text: String
    ) -> TranscriptionUtterance {
        TranscriptionUtterance(
            start: start,
            end: start + 0.3,
            channel: channel == .mic ? 0 : 1,
            speakerId: speakerId,
            persistentSpeakerId: nil,
            matchSimilarity: nil,
            transcript: text
        )
    }

    private func update(_ channel: UtteranceChannel, _ id: String, _ name: String) -> SpeakerNameUpdate {
        SpeakerNameUpdate(
            persistentSpeakerId: UUID(),
            diarizerSpeakerId: id,
            channel: channel,
            newName: name,
            previousName: nil,
            action: .named
        )
    }

    private func write(_ markdown: String) throws -> URL {
        let url = tempDirectory.appendingPathComponent("\(UUID().uuidString).md")
        try markdown.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
