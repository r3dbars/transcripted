import XCTest
@testable import TranscriptedCore

/// Saved word counts and the title gate must count words in languages written
/// without spaces, not one "word" per transcript segment.
final class TranscriptWordCountTests: XCTestCase {
    func testSpacedTextCountsWhitespaceSeparatedTokens() {
        XCTAssertEqual(TranscriptWordCount.count("Let's ship the Q4 plan - today."), 7)
        XCTAssertEqual(TranscriptWordCount.count("  "), 0)
    }

    func testJapaneseSegmentCountsMoreThanOneWord() {
        // "Next week's meeting will be on Tuesday afternoon" as one segment.
        XCTAssertGreaterThan(TranscriptWordCount.count("来週の会議は火曜日の午後です"), 3)
    }

    func testChineseAndThaiSegmentsCountMoreThanOneWord() {
        XCTAssertGreaterThan(TranscriptWordCount.count("我们明天下午讨论预算"), 2)
        XCTAssertGreaterThan(TranscriptWordCount.count("พรุ่งนี้เราจะประชุมเรื่องงบประมาณ"), 2)
    }

    func testMeetingWordCountsUseTheSameCounter() {
        let result = TranscriptionResult(
            micUtterances: [TranscriptionUtterance(start: 0, end: 2, channel: 0, speakerId: 0, persistentSpeakerId: nil, matchSimilarity: nil, transcript: "来週の会議は火曜日の午後です")],
            systemUtterances: [TranscriptionUtterance(start: 2, end: 4, channel: 1, speakerId: 0, persistentSpeakerId: nil, matchSimilarity: nil, transcript: "Sounds good to me")],
            duration: 4,
            processingTime: 0.1
        )
        XCTAssertEqual(result.micWordCount, TranscriptWordCount.count("来週の会議は火曜日の午後です"))
        XCTAssertEqual(result.systemWordCount, 4)
    }
}
