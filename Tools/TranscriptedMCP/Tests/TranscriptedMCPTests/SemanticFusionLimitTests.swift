import XCTest
@testable import transcripted_mcp

/// Pure value inputs to the reply builder: no index, embedding provider,
/// server or user library. Pins ranking contract B: word matches fill
/// `results`; meaning-only items go to `loose_matches` or nowhere.
final class SemanticFusionLimitTests: XCTestCase {
    /// A word match holds both query terms unless told otherwise.
    private func item(_ id: String, kind: ContextKind = .meeting, score: Double, match: SearchMatchKind = .words, terms: Set<Int> = [0, 1]) -> RankedSearchItem {
        RankedSearchItem(
            group: ContextSearchGroup(
                kind: kind, title: id, filename: id, entryId: kind == .meeting ? nil : "\(id)-entry",
                date: "2026-01-01", datetime: "2026-01-01T00:00:00Z", snippets: [], score: score, match: match
            ),
            score: score, strength: 0, terms: match == .words ? terms : []
        )
    }

    private func request(_ mode: SearchMode, count: Int, floor: Double = 0.5, state: SemanticSearchState = .ready) -> SemanticSearchFusion.Request {
        var request = SemanticSearchFusion.Request(
            query: SearchQuery("roadmap pricing"), requestedMode: mode, semanticState: state, kind: .all, speaker: nil, maxItems: count
        )
        request.looseMatchFloor = floor
        return request
    }

    func testWordMatchesAreNeverDisplacedByMeaningMatches() {
        let words = WordSearchOutcome(items: (0..<6).map { item("W\($0)", score: 0.2) }, presentTerms: [0, 1])
        let meaning = (0..<6).map { item("S\($0)", score: 0.99, match: .meaning) }

        let reply = SemanticSearchFusion.reply(request(.hybrid, count: 6), words: words, meaning: meaning)
        XCTAssertEqual(reply.results.map(\.filename), ["W0", "W1", "W2", "W3", "W4", "W5"])
        XCTAssertNil(reply.looseMatches, "a full page of word matches leaves no room for loose matches")
        XCTAssertEqual(reply.totalItemsMatched, 6)
        XCTAssertFalse(reply.truncated)
        XCTAssertEqual(reply.modeUsed, "hybrid")
    }

    func testLooseMatchesFillOnlyWhenWordMatchesFallShortAndClearTheFloor() {
        let words = WordSearchOutcome(items: [item("W0", score: 0.8)], presentTerms: [0, 1])
        let meaning = [
            item("W0", score: 0.97, match: .meaning),
            item("S0", score: 0.9, match: .meaning),
            item("S1", score: 0.8, match: .meaning),
            item("S2", score: 0.7, match: .meaning),
            item("S3", score: 0.6, match: .meaning),
            item("S4", score: 0.4, match: .meaning),
        ]

        let reply = SemanticSearchFusion.reply(request(.hybrid, count: 5), words: words, meaning: meaning)
        XCTAssertEqual(reply.results.map(\.filename), ["W0"])
        XCTAssertEqual(reply.looseMatches?.map(\.filename), ["S0", "S1", "S2"], "at most three, never a word match again")
        XCTAssertTrue(reply.looseMatches?.allSatisfy { $0.match == .meaning } == true)

        let high = SemanticSearchFusion.reply(request(.hybrid, count: 5, floor: 0.95), words: words, meaning: meaning)
        XCTAssertNil(high.looseMatches, "nothing clears the floor")
    }

    func testDefaultFloorLeavesLooseMatchesEmpty() {
        let meaning = [item("S0", score: 1, match: .meaning)]
        var defaults = request(.hybrid, count: 5)
        defaults.looseMatchFloor = SemanticSearchFusion.looseMatchFloor
        let reply = SemanticSearchFusion.reply(defaults, words: WordSearchOutcome(items: [], presentTerms: []), meaning: meaning)
        XCTAssertNil(reply.looseMatches)
        XCTAssertEqual(reply.matchQuality, "none")
    }

    func testSemanticModeReturnsMeaningMatchesAndCountsThem() {
        let words = WordSearchOutcome(items: [item("W0", score: 0.3)], presentTerms: [0])
        let meaning = (0..<4).map { item("S\($0)", score: 0.9 - Double($0) / 10, match: .meaning) }

        let reply = SemanticSearchFusion.reply(request(.semantic, count: 2), words: words, meaning: meaning)
        XCTAssertEqual(reply.modeUsed, "semantic")
        XCTAssertEqual(reply.results.map(\.filename), ["S0", "S1"])
        XCTAssertTrue(reply.results.allSatisfy { $0.match == .meaning })
        XCTAssertEqual(reply.totalItemsMatched, 4)
        XCTAssertTrue(reply.truncated)
        XCTAssertEqual(reply.matchQuality, "weak", "match quality is judged from word matches only")
        XCTAssertEqual(reply.missingTerms, ["pricing"])
    }

    func testModesWithoutMeaningSearchSayWhatRan() {
        let words = WordSearchOutcome(items: [item("W0", score: 1)], presentTerms: [0, 1])
        for mode in [SearchMode.hybrid, .semantic] {
            let loading = SemanticSearchFusion.reply(request(mode, count: 3, state: .loading), words: words, meaning: nil)
            XCTAssertEqual(loading.modeUsed, "lexical", "\(mode)")
            XCTAssertFalse(loading.semanticReady)
            XCTAssertEqual(loading.results.map(\.filename), ["W0"])
            XCTAssertTrue(loading.note?.contains("still loading") == true, "\(mode)")

            let unavailable = SemanticSearchFusion.reply(request(mode, count: 3, state: .unavailable), words: words, meaning: nil)
            XCTAssertEqual(unavailable.modeUsed, "lexical")
            XCTAssertTrue(unavailable.note?.contains("unavailable") == true)
        }
        let lexical = SemanticSearchFusion.reply(request(.lexical, count: 3), words: words, meaning: nil)
        XCTAssertEqual(lexical.modeUsed, "lexical")
        XCTAssertTrue(lexical.semanticReady)
        XCTAssertNil(lexical.note, "a strong word match in the requested mode needs no note")
    }

    func testOrderingIsScoreThenStrengthThenNewerAcrossKinds() {
        let utc = TimeZone(secondsFromGMT: -4 * 3600)!
        func ranked(_ id: String, kind: ContextKind, score: Double, strength: Double, datetime: String) -> RankedSearchItem {
            RankedSearchItem(
                group: ContextSearchGroup(kind: kind, title: id, filename: id, entryId: nil, date: "", datetime: datetime, snippets: []),
                score: score, strength: strength
            )
        }
        let sorted = SearchOrdering.sorted([
            ranked("weak-new", kind: .dictation, score: 0.4, strength: 9, datetime: "2026-10-09T00:00:00.000Z"),
            // A local wall-clock meeting half an hour after a UTC note.
            ranked("note", kind: .dictation, score: 1, strength: 2, datetime: "2026-10-07T00:30:00.000Z"),
            ranked("meeting", kind: .meeting, score: 1, strength: 2, datetime: "2026-10-06T21:00:00"),
            ranked("strong", kind: .writing, score: 1, strength: 5, datetime: "2026-01-01T00:00:00.000Z"),
        ], timeZone: utc)
        XCTAssertEqual(sorted.map(\.group.filename), ["strong", "meeting", "note", "weak-new"])
    }
}
