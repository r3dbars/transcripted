import XCTest
@testable import transcripted_mcp

final class DeferredMeetingSnippetTests: MeaningFixtureCase {
    func testBoundedSelectionPreservesPassageSummaryAndTies() {
        let query = SearchQuery("beacon harbor")
        let profile = TermProfile(libraryWeights: [1, 1], present: [0, 1], common: [], fellBackToFiller: false)
        func turn(_ position: Int64, _ start: Double, _ text: String, terms: Set<Int> = [0], strength: Double = 1) -> MeetingTurnCandidates.Turn {
            .init(position: position, terms: terms, strength: strength, speaker: "You", start: start, text: text)
        }
        let turns = [
            turn(1, 10.1, "Passage"),
            turn(10, 10.9, "Passage", terms: [0, 1]),
            turn(20, 20, "Repeated", strength: 2),
            turn(21, 20, "Repeated", strength: 2),
            turn(22, 22, "Later tie", strength: 2),
            turn(30, 30, "Both", terms: [0, 1]),
            turn(40, 40, "Weaker")
        ]
        let summary = SummaryCandidate(terms: [0], strength: 1, title: "Beacon", attendees: "", decisions: "Harbor",
                                       actionItems: "", openQuestions: "", date: "", datetime: "")
        func texts(_ limit: Int, summaryLeads: Bool, includeSummary: Bool = true) -> [String] {
            let context = WordScoringContext(query: query, profile: profile, snippetsPerItem: limit)
            let plan = MeetingSnippetPlan(turns: turns, passagePositions: [1], summary: includeSummary ? summary : nil,
                                          summaryLeads: summaryLeads, labelSpeakers: [])
            var summariesFormatted = 0
            let render = context.meetingSnippetRenderer(plan, speakerTurns: []) { words, summary, limit in
                summariesFormatted += 1
                return TranscriptIndex.summarySearchSnippets(words: words, summary: summary, limit: limit)
            }
            XCTAssertEqual(summariesFormatted, 0)
            let snippets = render()
            XCTAssertEqual(summariesFormatted, includeSummary ? 1 : 0)
            return snippets.map(\.text)
        }
        XCTAssertEqual(texts(1, summaryLeads: false), ["Passage"])
        XCTAssertEqual(texts(1, summaryLeads: true), ["Title: Beacon"])
        XCTAssertEqual(texts(5, summaryLeads: false), ["Passage", "Title: Beacon", "Both", "Repeated", "Repeated"])
        XCTAssertEqual(texts(5, summaryLeads: true), ["Title: Beacon", "Decisions: Harbor", "Passage", "Passage", "Both"])
        XCTAssertEqual(texts(5, summaryLeads: false, includeSummary: false), ["Passage", "Both", "Repeated", "Repeated", "Later tie"])
    }

    func testDeepSpeakerMatchAndMissingPassageMatchEagerReply() async throws {
        // The comparison command eagerly formats at least 24 matches.
        // Keep this corpus inside that window so it is a complete oracle.
        let promoted = "Call_2026-05-01_10-00-00"
        try writeTalk(promoted, ["The beacon stays until the ferry returns.", "Leave the lamp on for the return trip."])
        for day in 2...20 {
            try writeTalk(String(format: "Call_2026-05-%02d_10-00-00", day), title: "Priya", [
                "Priya will bring the departure schedule.", "Keep a copy of the departure schedule."
            ])
        }
        embedder.pinQueries()
        embedder.pin("beacon", similarity: 0.99)
        let index = try makeMeaningIndex()
        await indexMeaning(index)
        func checkedReply() throws -> ContextSearchResult {
            let eager = try index.compareSearchContext(query: "Priya", maxItems: 2, snippetsPerItem: 3)
            XCTAssertFalse(eager.lexical.results.contains { $0.filename == promoted })
            let reply = try index.searchContext(query: "Priya", speaker: nil, kind: .all, dateFrom: nil, dateTo: nil,
                                                maxItems: 2, mode: .hybrid, noteBackgroundActivity: false)
            XCTAssertEqual(try encoded(reply), try encoded(XCTUnwrap(eager.hybrid)))
            XCTAssertEqual(reply.results.first?.filename, promoted)
            XCTAssertEqual(reply.totalItemsMatched, 20)
            return reply
        }
        _ = try checkedReply()
        try execute("DELETE FROM meaning_texts WHERE id IN (SELECT id FROM meaning_passages WHERE filename = '\(promoted)')")
        let fallback = try checkedReply()
        XCTAssertEqual(fallback.results.first?.snippets.map(\.text), ["Leave the lamp on for the return trip."])

        // Live word stamps invalidate every vector. Hybrid now returns the lexical prefix.
        try execute("UPDATE meetings SET json_modified_at = json_modified_at + 60")
        let hybrid = try index.searchContext(query: "Priya", speaker: nil, kind: .all, dateFrom: nil, dateTo: nil,
                                             maxItems: 2, mode: .hybrid, noteBackgroundActivity: false)
        let lexical = try index.searchContext(query: "Priya", speaker: nil, kind: .all, dateFrom: nil, dateTo: nil, maxItems: 2)
        XCTAssertEqual(try encoded(hybrid), try encoded(lexical))
    }

    func testCompareSearchKeepsTextOfAWordOnlyEntryRankedPastTheWordPrefix() async throws {
        // Many meetings beat the note on words; the note has no vector, so
        // hybrid ranking lifts it above them on its word-only score.
        for day in 1...30 {
            try writeTalk(String(format: "Call_2026-05-%02d_10-00-00", day), title: "Priya", [
                "Priya will bring the departure schedule.", "Priya says keep a copy of the departure schedule."
            ])
        }
        let note = "A long note about the harbor lighthouse rota, the ferry timetable and the spare keys; Priya came up once near the end."
        try writeDictations([note])
        embedder.refuseDocuments(containing: "lighthouse")
        embedder.pinQueries()
        let index = try makeMeaningIndex()
        await indexMeaning(index)

        let words = try index.wordSearch(query: SearchQuery("Priya"), speaker: nil, kind: .all, dateFrom: nil, dateTo: nil, snippetItems: nil)
        let wordRank = try XCTUnwrap(words.items.firstIndex { $0.group.kind == .dictation })
        XCTAssertGreaterThanOrEqual(wordRank, 24, "the note sits past the first two dozen word matches")

        let comparison = try index.compareSearchContext(query: "Priya", maxItems: 5, snippetsPerItem: 2)
        let hybrid = try XCTUnwrap(comparison.hybrid)
        let entry = try XCTUnwrap(hybrid.results.first { $0.kind == .dictation }, "hybrid lifts the note into the top five")
        let quote = try XCTUnwrap(entry.snippets.first?.text)
        XCTAssertTrue(quote.contains("Priya"), "a lifted note keeps its text: \(quote)")

        let reply = try index.searchContext(query: "Priya", speaker: nil, kind: .all, dateFrom: nil, dateTo: nil,
                                            maxItems: 5, mode: .hybrid, snippetsPerItem: 2, noteBackgroundActivity: false)
        XCTAssertEqual(try encoded(reply), try encoded(hybrid))
    }

    func testSelectionFormatsOnlyReturnedPlansFromOriginalRead() async throws {
        for day in 1...12 {
            try writeTalk(String(format: "Call_2026-05-%02d_10-00-00", day), [
                "The launch checklist is on the table.", "Keep the original checklist until Friday."
            ])
        }
        let index = try makeMeaningIndex()
        await indexMeaning(index)
        let query = SearchQuery("Priya")
        let words = try index.wordSearch(query: query, speaker: nil, kind: .all, dateFrom: nil, dateTo: nil, snippetItems: nil)
        XCTAssertEqual(words.items.count, 12)
        try execute("UPDATE utterances SET text = 'A replacement turn' WHERE speaker_name = 'Priya Raman'")
        var formatted = 0
        let counted = try words.items.map { item in
            var item = item
            XCTAssertTrue(item.group.snippets.isEmpty)
            let render = try XCTUnwrap(item.deferredMeetingSnippets)
            item.deferredMeetingSnippets = { formatted += 1; return render() }
            return item
        }
        let pool = WordSearchOutcome(items: counted, presentTerms: words.presentTerms)
        let meaning = try XCTUnwrap(index.meaning)
        let snapshot = try XCTUnwrap(meaning.snapshot())
        for mode in [SearchMode.hybrid, .semantic] {
            let ranked = MeaningRanking.rank(snapshot: snapshot, query: try XCTUnwrap(meaning.queryVector("Priya")),
                coverage: meaning.coverage(for: query), termCount: 1,
                scope: .init(kind: .all, speaker: nil, dateFrom: nil, dateTo: nil), words: pool,
                mode: mode == .hybrid ? .hybrid : .semantic, liveStamps: try index.fileStamps())
            formatted = 0
            let shown = ranked.ordered.prefix(2)
            let items = MeaningRanking.items(shown, snapshot: snapshot,
                details: meaning.store.passageDetails(ids: MeaningRanking.detailIDs(shown, snapshot: snapshot)),
                speaker: nil, queryWords: ["priya"], snippetsPerItem: 3)
            XCTAssertEqual(items.count, 2)
            XCTAssertEqual(formatted, mode == .hybrid ? 2 : 0)
        }
        formatted = 0
        let reply = SemanticSearchFusion.reply(.init(query: query, requestedMode: .hybrid, meaningState: .ready,
            kind: .all, speaker: nil, maxItems: 3), words: pool, meaning: nil)
        XCTAssertEqual(formatted, 3)
        XCTAssertEqual(reply.results.flatMap { $0.snippets.map(\.text) }, Array(repeating: "Keep the original checklist until Friday.", count: 3))
    }
}
