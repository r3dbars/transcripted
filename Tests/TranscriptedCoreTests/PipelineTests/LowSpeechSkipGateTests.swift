import XCTest
@testable import TranscriptedCore

/// Promise: with "Skip meetings with no real talk" off, no meeting is ever
/// skipped. With it on, a meeting is skipped only when its detected speech is
/// strictly under the person's minimum; speech is counted from the utterances'
/// time ranges, once even where two voices overlap.
final class LowSpeechSkipGateTests: XCTestCase {

    private func utterance(_ start: Double, _ end: Double, channel: Int = 1) -> TranscriptionUtterance {
        TranscriptionUtterance(
            start: start,
            end: end,
            channel: channel,
            speakerId: 0,
            persistentSpeakerId: nil,
            matchSimilarity: nil,
            transcript: "placeholder words"
        )
    }

    // MARK: Decision

    func testSwitchOffNeverSkipsEvenWithNoSpeechAtAll() {
        XCTAssertFalse(LowSpeechSkipGate.shouldSkip(speechSeconds: 0, minimum: nil))
        XCTAssertFalse(LowSpeechSkipGate.shouldSkip(speechSeconds: 3, minimum: nil))
    }

    func testBelowTheMinimumIsSkipped() {
        XCTAssertTrue(LowSpeechSkipGate.shouldSkip(speechSeconds: 0, minimum: 30))
        XCTAssertTrue(LowSpeechSkipGate.shouldSkip(speechSeconds: 29.9, minimum: 30))
    }

    func testExactlyTheMinimumIsKept() {
        XCTAssertFalse(LowSpeechSkipGate.shouldSkip(speechSeconds: 30, minimum: 30))
    }

    func testAboveTheMinimumIsKept() {
        XCTAssertFalse(LowSpeechSkipGate.shouldSkip(speechSeconds: 30.1, minimum: 30))
        XCTAssertFalse(LowSpeechSkipGate.shouldSkip(speechSeconds: 600, minimum: 60))
    }

    func testEachChoiceDecidesOnItsOwnAmount() {
        XCTAssertFalse(LowSpeechSkipGate.shouldSkip(speechSeconds: 20, minimum: 15))
        XCTAssertTrue(LowSpeechSkipGate.shouldSkip(speechSeconds: 20, minimum: 30))
        XCTAssertTrue(LowSpeechSkipGate.shouldSkip(speechSeconds: 45, minimum: 60))
    }

    // MARK: Measuring speech

    func testNoUtterancesMeansNoSpeech() {
        XCTAssertEqual(LowSpeechSkipGate.speechSeconds(of: []), 0)
    }

    func testSeparateTurnsAddUp() {
        let total = LowSpeechSkipGate.speechSeconds(of: [utterance(0, 10), utterance(20, 25)])
        XCTAssertEqual(total, 15, accuracy: 0.0001)
    }

    func testTwoVoicesTalkingOverEachOtherCountOnce() {
        let total = LowSpeechSkipGate.speechSeconds(of: [
            utterance(0, 10, channel: 0),
            utterance(5, 15, channel: 1),
            utterance(6, 8, channel: 1)
        ])
        XCTAssertEqual(total, 15, accuracy: 0.0001)
    }

    func testBothChannelsCountTowardTheTotal() {
        let result = TranscriptionResult(
            micUtterances: [utterance(0, 12, channel: 0)],
            systemUtterances: [utterance(30, 48, channel: 1)],
            systemSpeakerContexts: [:],
            micSpeakerContexts: [:],
            duration: 60,
            processingTime: 1,
            droppedSegments: 0
        )
        XCTAssertEqual(result.speechSeconds, 30, accuracy: 0.0001)
        XCTAssertFalse(LowSpeechSkipGate.shouldSkip(speechSeconds: result.speechSeconds, minimum: 30))
    }

    func testBackwardsOrNonFiniteRangesAddNothing() {
        let total = LowSpeechSkipGate.speechSeconds(of: [
            utterance(10, 5),
            utterance(.nan, 4),
            utterance(2, .infinity),
            utterance(1, 3)
        ])
        XCTAssertEqual(total, 2, accuracy: 0.0001)
    }
}
