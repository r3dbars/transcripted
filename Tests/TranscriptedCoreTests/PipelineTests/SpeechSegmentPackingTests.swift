import XCTest
import TranscriptedCore

final class SpeechSegmentPackingTests: XCTestCase {
    func testEarlyOpeningWordStaysWithNextSpeaker() {
        // Synthetic Parakeet turn change. "Maybe" starts at 4.465 s in the
        // packed audio, but its first token precedes the 4.215 s gap midpoint.
        let pieces = SpeechSegmentPacking.split(
            tokens: [
                .init(text: " go", startSeconds: 3.68),
                .init(text: "?", startSeconds: 3.92),
                .init(text: " Ma", startSeconds: 4.16),
                .init(text: "y", startSeconds: 4.32),
                .init(text: "be", startSeconds: 4.48),
                .init(text: " the", startSeconds: 4.64)
            ],
            ranges: [39_920..<63_440, 71_440..<98_880]
        )
        XCTAssertEqual(pieces, ["go?", "Maybe the"])
    }

    func testSplitKeepsClosingWordAndGivesTieToNextSpeaker() {
        let pieces = SpeechSegmentPacking.split(
            tokens: [
                .init(text: " final", startSeconds: 1.169),
                .init(text: " I", startSeconds: 1.170)
            ],
            ranges: [0..<16_000, 24_000..<40_000]
        )
        XCTAssertEqual(pieces, ["final", "I"])
    }

    func testShortGapDoesNotMoveSplitIntoPreviousSpeech() {
        let pieces = SpeechSegmentPacking.split(
            tokens: [
                .init(text: " still", startSeconds: 0.8),
                .init(text: " here", startSeconds: 0.99),
                .init(text: " Yes", startSeconds: 1.05)
            ],
            ranges: [0..<8_000, 8_400..<16_400],
            sampleRate: 8_000
        )
        XCTAssertEqual(pieces, ["still here", "Yes"])
    }
}
