import XCTest
@testable import transcripted_mcp

final class SearchTruncationTests: XCTestCase {
    func testCountsAreTheRealPoolWhicheverRankingRan() {
        func item(_ filename: String, score: Double) -> RankedSearchItem {
            RankedSearchItem(
                group: ContextSearchGroup(kind: .meeting, title: filename, filename: filename, entryId: nil, date: "2026-04-07", datetime: "2026-04-07T09:00:00", snippets: []),
                score: score, strength: 0
            )
        }
        let words = WordSearchOutcome(items: [item("word-a", score: 1), item("word-b", score: 0.6)], presentTerms: [0])
        let request = SemanticSearchFusion.Request(
            query: SearchQuery("roadmap"), requestedMode: .hybrid, meaningState: .ready, kind: .meeting, speaker: nil, maxItems: 1
        )
        let wordsOnly = SemanticSearchFusion.reply(request, words: words, meaning: nil)
        XCTAssertEqual(wordsOnly.results.map(\.filename), ["word-a"])
        XCTAssertEqual(wordsOnly.totalItemsMatched, 2)
        XCTAssertTrue(wordsOnly.truncated)
        XCTAssertEqual(wordsOnly.modeUsed, "lexical")

        // The meaning ranking hands over only the items it shows, with the
        // size of the pool they were cut from.
        let pool = (0..<7).map {
            MeaningRanking.Candidate(
                key: "meaning-\($0)", score: 0.9, strength: 0, datetime: "", position: nil, similarity: 0.9, terms: [0], word: nil
            )
        }
        let ranked = SemanticSearchFusion.MeaningRun(
            outcome: MeaningRanking.Outcome(ordered: pool, topSimilarity: 0.9, topLead: 0.01, topTerms: [0], vectorsInScope: 12),
            items: [item("meaning-0", score: 0.9)]
        )
        let meaning = SemanticSearchFusion.reply(request, words: words, meaning: ranked)
        XCTAssertEqual(meaning.results.map(\.filename), ["meaning-0"])
        XCTAssertEqual(meaning.totalItemsMatched, 7)
        XCTAssertTrue(meaning.truncated)
        XCTAssertEqual(meaning.modeUsed, "hybrid")
        XCTAssertTrue(meaning.semanticReady)
    }

    func testContextReportsOmittedMatchesForEveryKindAndMixedQueries() throws {
        let root = makeTempDir()
        defer { removeTempDir(root) }
        let indexDirectory = root.appendingPathComponent("index")
        try FileManager.default.createDirectory(at: indexDirectory, withIntermediateDirectories: true)
        let index = try TranscriptIndex(indexDir: indexDirectory)
        for number in 0..<3 {
            try writeFixture(makeFixtureJSON(utterances: [("system_0", 0, 5, "Needle fixture")]), filename: "Call_fixture_\(number)", to: root)
        }
        try writeFixture(makeDictationDayJSON(entries: (0..<3).map {
            ("dictation-\($0)", "2026-04-07T09:15:00Z", "Fixture", "Needle fixture", "Notes", "copied")
        }), filename: "Dictations_2026-04-07", to: root)
        let entries: [WritingFixtureEntry] = (0..<3).map {
            ("writing-\($0)", "2026-04-07T09:15:00Z", "09:15 AM - Fixture", "Notes", nil, 2, 14, 0, "Needle fixture")
        }
        try writeFixture(makeWritingDayMarkdown(date: "2026-04-07", entries: entries), filename: "Writing_2026-04-07", to: root)
        try index.reconcile(meetingDirs: [root], dictationDirs: [root], writingDirs: [root])

        for kind: ContextKind in [.meeting, .dictation, .writing, .all] {
            let capped = try index.searchContext(query: "needle", speaker: nil, kind: kind, dateFrom: nil, dateTo: nil, maxItems: 1)
            XCTAssertEqual(capped.results.count, 1, "\(kind)")
            XCTAssertGreaterThan(capped.totalItemsMatched, 1, "\(kind)")
            XCTAssertTrue(capped.truncated, "\(kind)")

            let complete = try index.searchContext(query: "needle", speaker: nil, kind: kind, dateFrom: nil, dateTo: nil, maxItems: 10)
            XCTAssertEqual(complete.totalItemsMatched, kind == .all ? 9 : 3)
            XCTAssertFalse(complete.truncated, "\(kind)")
        }
        let speakerOnly = try index.searchContext(query: "needle", speaker: "Jenny", kind: .all, dateFrom: nil, dateTo: nil, maxItems: 1)
        XCTAssertEqual(speakerOnly.totalItemsMatched, 3)
        XCTAssertTrue(speakerOnly.truncated)
        XCTAssertTrue(speakerOnly.results.allSatisfy { $0.kind == .meeting })
    }
}
