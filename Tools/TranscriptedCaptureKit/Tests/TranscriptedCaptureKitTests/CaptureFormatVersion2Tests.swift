import XCTest
@testable import TranscriptedCaptureKit

/// `format_version: 2` meetings: `[MM:SS] **Speaker:** text` rows whose
/// channel comes from the frontmatter, plus `recorded_at`.
final class CaptureFormatVersion2Tests: XCTestCase {
    private let captureID = "5E9A0000-0000-0000-0000-0000000000E3"

    private func v2Meeting() -> String {
        """
        ---
        title: "Quick notes"
        capture_id: "\(captureID)"
        capture_type: meeting
        format_version: 2
        transcript_style: styled
        recorded_at: 2026-11-26T19:58:41-06:00
        date: 2026-11-26
        time: 19:58:41
        duration: "8:34"
        total_word_count: 18
        speakers:
          - id: "0"
            channel: mic
            name: "Dana"
            confidence: high
            source: db
          - id: "1"
            channel: system
            db_id: "22222222-2222-2222-2222-222222222222"
            name: "Speaker 1"
            confidence: unknown
            source: db_pending
          - id: "2"
            channel: system
            name: "Dana"
            confidence: unknown
            source: db_pending
        ---

        # Quick notes

        Recorded Nov 26, 2026 at 7:58 PM  •  8 min, 34 sec  •  18 words  •  4 turns

        ## Summary

        Two bids were compared. The current vendor stays.

        ## Transcript

        [00:00] **You:** Thanks for making time today.

        [00:04] **Speaker 1:** Happy to help.

        [00:09] **Mic/Dana:** Dana in the room.

        [00:12] **Dana:** And Dana on the call.

        """
    }

    func testParsesV2RowsWithFrontmatterChannels() throws {
        let parsed = try XCTUnwrap(CaptureMarkdownParser.parseMeeting(from: v2Meeting()))

        XCTAssertEqual(parsed.formatVersion, 2)
        XCTAssertEqual(parsed.transcriptStyle, "styled")
        XCTAssertEqual(parsed.datetime, "2026-11-26T19:58:41")
        XCTAssertEqual(parsed.utterances.map(\.start), [0, 4, 9, 12])
        XCTAssertEqual(parsed.utterances.map(\.text), [
            "Thanks for making time today.",
            "Happy to help.",
            "Dana in the room.",
            "And Dana on the call.",
        ], "the summary section is not a transcript row")
        let names = Dictionary(uniqueKeysWithValues: parsed.speakers.map { ($0.id, $0.name) })
        XCTAssertEqual(parsed.utterances.map(\.speakerId), [
            parsed.utterances[0].speakerId, "system_1", parsed.utterances[2].speakerId, parsed.utterances[3].speakerId,
        ])
        XCTAssertTrue(parsed.utterances[0].speakerId.hasPrefix("mic_"), "a bare You is the mic")
        XCTAssertTrue(parsed.utterances[2].speakerId.hasPrefix("mic_"), "Mic/Dana spells out the mic")
        XCTAssertTrue(parsed.utterances[3].speakerId.hasPrefix("system_"), "a bare name on both channels reads as the call")
        XCTAssertEqual(names["system_1"], "Speaker 1")
        XCTAssertEqual(
            parsed.speakers.first { $0.id == "system_1" }?.persistentSpeakerId,
            "22222222-2222-2222-2222-222222222222"
        )
    }
}
