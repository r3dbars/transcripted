import XCTest
@testable import transcripted_mcp

/// Promises about how a typed `search` query turns into words to look for.
/// Each test goes in through `SearchQuery` or `TranscriptIndex.searchContext`
/// and checks what comes back, never how the query is built inside.
final class SearchQueryTests: XCTestCase {
    private var tempDir: URL!
    private var captureDir: URL!
    private var indexDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = makeTempDir()
        captureDir = tempDir.appendingPathComponent("captures", isDirectory: true)
        indexDir = tempDir.appendingPathComponent("index", isDirectory: true)
        try! FileManager.default.createDirectory(at: captureDir, withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: indexDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        removeTempDir(tempDir)
        tempDir = nil
        captureDir = nil
        indexDir = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeIndex() throws -> TranscriptIndex {
        let index = try TranscriptIndex(indexDir: indexDir)
        try index.reconcile(meetingDirs: [captureDir], dictationDirs: [captureDir], writingDirs: [captureDir])
        return index
    }

    /// One dictation day file; entry `i` is captured at 09:15:<i> on that day.
    private func writeDictations(_ texts: [String], date: String = "2026-04-07") throws {
        let compact = date.replacingOccurrences(of: "-", with: "")
        var entries: [(id: String, createdAt: String, title: String, text: String, sourceAppName: String, delivery: String)] = []
        for (offset, text) in texts.enumerated() {
            let second = String(format: "%02d", offset)
            entries.append((
                "dictation-\(compact)-0915\(second)-000",
                "\(date)T09:15:\(second)-0500",
                "Note \(offset)",
                text,
                "Notes",
                "pasted"
            ))
        }
        try writeFixture(
            makeDictationDayJSON(date: date, markdownFilename: "Dictations_\(date).md", entries: entries),
            filename: "Dictations_\(date)",
            to: captureDir
        )
    }

    private func search(_ index: TranscriptIndex, _ query: String, kind: ContextKind = .all) throws -> ContextSearchResult {
        try index.searchContext(query: query, speaker: nil, kind: kind, dateFrom: nil, dateTo: nil, maxItems: 10, mode: .lexical)
    }

    private func texts(_ result: ContextSearchResult) -> [String] {
        result.results.flatMap { $0.snippets.map(\.text) }
    }

    // MARK: - 1. Filler words are dropped

    func testQuestionFillerAndFunctionWordsAreDroppedFromTheSearchedWords() {
        let query = SearchQuery("what did we decide about the pricing?")
        XCTAssertEqual(query.terms.map(\.word), ["decide", "pricing"])
        XCTAssertFalse(query.isEmpty)
    }

    func testSearchReportsOnlyTheContentWordsItSearched() throws {
        try writeDictations(["We decided the pricing tiers on Tuesday"])
        let index = try makeIndex()
        let result = try search(index, "what did we decide about the pricing?")
        XCTAssertEqual(result.queryTerms, ["decide", "pricing"])
    }

    // MARK: - 2. A filler-only query needs every word

    func testFillerOnlyQueryFallsBackToAllItsWordsAndRequiresEveryOne() {
        let query = SearchQuery("what did we say")
        XCTAssertEqual(query.terms.map(\.word), ["what", "did", "we", "say"])
        XCTAssertTrue(query.requiresEveryTerm)
        XCTAssertNotNil(query.matchExpression())
    }

    func testFillerOnlyQueryNeverMatchesCapturesHoldingJustOneFillerWord() throws {
        try writeDictations([
            "what a lovely morning by the lake",
            "did the dishes before lunch",
            "we went hiking near the ridge",
            "say hello to grandma for me",
            "what a mess, honestly",
            "we should repaint the fence",
            "what did we say to the landlord yesterday",
            // Two or three of the four words are still not all of them.
            "what did the plumber charge",
            "we say grace before dinner",
            "what did we order for the party",
        ])
        let index = try makeIndex()
        let result = try search(index, "what did we say")

        XCTAssertEqual(result.results.count, 1, "only the capture holding all four words may match; got \(texts(result))")
        XCTAssertEqual(result.totalItemsMatched, 1)
        XCTAssertEqual(result.results.first?.entryId, "dictation-20260407-091506-000")
    }

    // MARK: - 3. FTS syntax in user text is harmless

    func testFTSSyntaxAndOddCharactersInTheQueryNeverBreakSearch() throws {
        try writeDictations([
            "Dana's budget for the pricing review is final",
            "Priya don't forget the budget sheet",
        ])
        let index = try makeIndex()

        let longQuery = String(String(repeating: "pricing budget (\"col:x* ", count: 120).prefix(2_000))
        XCTAssertEqual(longQuery.count, 2_000)

        let hostile = [
            "\"pricing\"",
            "\"pricing budget\" AND review",
            "pricing OR budget",
            "pricing NOT budget",
            "NOT pricing",
            "AND",
            "OR OR OR",
            "NEAR(pricing budget, 3)",
            "pricing NEAR budget",
            "text:pricing",
            "title:budget filename:x",
            "{text title}: pricing",
            "pric*",
            "*",
            "budget*review",
            "(pricing",
            "pricing)",
            "((pricing) OR (budget",
            "\"unbalanced pricing",
            "pricing\"",
            "\"\"\"",
            "don't",
            "Dana's",
            "Dana's budget",
            "'",
            "''pricing''",
            "-pricing +budget ^review",
            "pricing; DROP TABLE utterances; --",
            "🎉 pricing 🔥",
            "pricing\u{0000}budget",
            "   ",
            longQuery,
        ]
        for raw in hostile {
            let query = SearchQuery(raw)
            _ = query.matchExpression()
            _ = query.matchExpression(columns: ["text"])
            XCTAssertNoThrow(try search(index, raw), "search threw for query \(raw.prefix(60))")
        }
    }

    func testQuotedWordStillFindsTheCaptureThatSaysIt() throws {
        try writeDictations(["Dana's budget for the pricing review is final"])
        let index = try makeIndex()
        let result = try search(index, "\"pricing\"")
        XCTAssertEqual(result.results.count, 1)
    }

    func testEmojiOnlyQueryHasNoTermsAndNoMatch() throws {
        try writeDictations(["Dana's budget for the pricing review is final"])
        let index = try makeIndex()

        let query = SearchQuery("🎉🔥🙂")
        XCTAssertTrue(query.terms.isEmpty)
        XCTAssertTrue(query.isEmpty)

        let result = try search(index, "🎉🔥🙂")
        XCTAssertEqual(result.matchQuality, "none")
        XCTAssertTrue(result.results.isEmpty)
    }

    // MARK: - 4. Spacing variants

    func testCamelCaseQueryWordFindsCaptureThatSplitItIntoTwoWords() throws {
        try writeDictations([
            "Marcus wants to demo the tide line dashboard on Friday",
            "Priya fixed the kettle",
        ])
        let index = try makeIndex()
        let result = try search(index, "TideLine")
        XCTAssertEqual(result.results.map(\.entryId), ["dictation-20260407-091500-000"])
    }

    func testTwoWordQueryFindsCaptureThatWroteItAsOneCamelCaseWord() throws {
        try writeDictations([
            "Priya fixed the kettle",
            "The TideLine dashboard is live for everyone",
        ])
        let index = try makeIndex()
        let result = try search(index, "tide line")
        XCTAssertEqual(result.results.map(\.entryId), ["dictation-20260407-091501-000"])
    }

    // MARK: - 5. Possessives

    func testPossessiveIsSearchedAsTheBareName() {
        let query = SearchQuery("Dana's budget")
        XCTAssertEqual(query.terms.map(\.word), ["dana", "budget"])
    }
}
