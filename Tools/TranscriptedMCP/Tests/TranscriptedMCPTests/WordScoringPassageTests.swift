import XCTest
@testable import transcripted_mcp

/// Promise: a meeting is scored by its best passage that counts as a match.
/// A summary or a window of turns holding only common words cannot carry a
/// meeting, and it cannot hide a transcript passage that holds a real
/// search word. Pure values, no index.
final class WordScoringPassageTests: XCTestCase {
    /// "zeppelin" is rare; "weekly" and "update" are common words here.
    private let query = SearchQuery("zeppelin weekly update")
    private var profile: TermProfile {
        TermProfile(libraryWeights: [1, 2, 2], present: [0, 1, 2], common: [1, 2], fellBackToFiller: false)
    }

    private func turn(_ position: Int64, _ terms: Set<Int>) -> MeetingTurnCandidates.Turn {
        MeetingTurnCandidates.Turn(position: position, terms: terms, strength: 1, speaker: "Dana", start: Double(position), text: "turn \(position)")
    }

    private func summary(_ terms: Set<Int>) -> SummaryCandidate {
        SummaryCandidate(
            terms: terms, strength: 5, title: "Weekly update", attendees: "", decisions: "", actionItems: "", openQuestions: "",
            date: "2026-05-01", datetime: "2026-05-01T10:00:00"
        )
    }

    private func items(turns: [MeetingTurnCandidates.Turn], summary: SummaryCandidate?) -> [RankedSearchItem] {
        let context = WordScoringContext(query: query, profile: profile, snippetsPerItem: 3)
        let meeting = MeetingTurnCandidates(date: "2026-05-01", datetime: "2026-05-01T10:00:00", turns: turns)
        return context.meetingItems(
            turns: turns.isEmpty ? [:] : ["Call_2026-05-01_10-00-00": meeting],
            summaries: summary.map { ["Call_2026-05-01_10-00-00": $0] } ?? [:]
        ).items
    }

    func testATranscriptPassageCarriesAMeetingWhoseSummaryHoldsOnlyCommonWords() throws {
        let found = try XCTUnwrap(items(turns: [turn(1, [0])], summary: summary([1, 2])).first)
        XCTAssertEqual(found.group.matchedTerms, ["zeppelin"])
    }

    func testASummaryOfOnlyCommonWordsIsNotAMatchOnItsOwn() {
        XCTAssertTrue(items(turns: [], summary: summary([1, 2])).isEmpty)
    }

    func testAWindowWithARealWordBeatsAWindowOfCommonWords() throws {
        let found = try XCTUnwrap(items(turns: [turn(1, [1]), turn(2, [2]), turn(20, [0])], summary: nil).first)
        XCTAssertEqual(found.group.matchedTerms, ["zeppelin"])
    }

    func testCommonWordsStillAddToAPassageThatHoldsARealWord() throws {
        let alone = try XCTUnwrap(items(turns: [turn(1, [0])], summary: nil).first)
        let together = try XCTUnwrap(items(turns: [turn(1, [0, 1])], summary: nil).first)
        XCTAssertGreaterThan(together.score, alone.score)
    }
}
