import XCTest
@testable import transcripted_mcp

/// Records what the embedder is asked to embed.
private final class RecordingEmbeddingProvider: EmbeddingProvider, @unchecked Sendable {
    let modelID = "recording.v1"
    let dimension = 3
    let isAvailable = true

    private let lock = NSLock()
    private var lengths: [Int] = []

    var calls: Int {
        lock.lock()
        defer { lock.unlock() }
        return lengths.count
    }

    var longestText: Int {
        lock.lock()
        defer { lock.unlock() }
        return lengths.max() ?? 0
    }

    func reset() {
        lock.lock()
        lengths = []
        lock.unlock()
    }

    func embed(_ text: String) -> [Float]? {
        lock.lock()
        lengths.append(text.count)
        lock.unlock()
        return text.isEmpty ? nil : [1, 0, 0]
    }
}

/// Promise: the default `hybrid` search does not pay for meaning search while
/// loose matches are off. It never calls the embedder and says it ran a word
/// search, while `semantic_ready` still reports the real state. Whatever the
/// mode, the embedder never receives more than the query cap.
final class SearchEmbedderUseTests: WordSearchFixtureCase {
    private var provider: RecordingEmbeddingProvider!

    override func setUp() {
        super.setUp()
        provider = RecordingEmbeddingProvider()
    }

    override func tearDown() {
        provider = nil
        super.tearDown()
    }

    private func pricingIndex() throws -> TranscriptIndex {
        try writeMeeting("Call_2026-03-20_10-00-00", date: "2026-03-20T10:00:00-0500", utterances: [
            ("system_0", 0, 5, "Priya said the pricing is final"),
        ])
        try writeDictations(["Send Dana the pricing sheet"])
        let index = try makeIndex(embeddingProvider: provider)
        XCTAssertEqual(index.semanticSearchState, .ready)
        provider.reset()
        return index
    }

    func testDefaultHybridNeverCallsTheEmbedderWhileLooseMatchesAreOff() throws {
        let index = try pricingIndex()

        let result = try search(index, "what did we decide about pricing", mode: .hybrid)
        XCTAssertEqual(provider.calls, 0)
        XCTAssertEqual(result.modeUsed, "lexical")
        XCTAssertTrue(result.semanticReady, "the meaning index is ready even though it was not used")
        XCTAssertEqual(result.results.count, 2)
    }

    func testHybridUsesMeaningSearchWhenLooseMatchesAreOn() throws {
        let index = try pricingIndex()

        let result = try index.searchContext(
            query: "pricing", speaker: nil, kind: .all, dateFrom: nil, dateTo: nil, mode: .hybrid, looseMatchFloor: 0.5
        )
        XCTAssertGreaterThan(provider.calls, 0)
        XCTAssertEqual(result.modeUsed, "hybrid")
    }

    func testTheEmbedderNeverSeesMoreThanTheQueryCap() throws {
        let index = try pricingIndex()
        let huge = String(repeating: "pricing budget forecast ", count: 1_000)
        XCTAssertGreaterThan(huge.count, SearchQuery.maxQueryCharacters)

        _ = try search(index, huge, mode: .semantic)
        XCTAssertGreaterThan(provider.calls, 0)
        XCTAssertLessThanOrEqual(provider.longestText, SearchQuery.maxQueryCharacters)

        provider.reset()
        let store = try XCTUnwrap(index.embeddingStore)
        _ = store.semanticSearchUtterancesIfAvailable(query: huge, speaker: nil, dateFrom: nil, dateTo: nil)
        _ = store.semanticSearchDictationEntriesIfAvailable(query: huge, dateFrom: nil, dateTo: nil)
        XCTAssertEqual(provider.calls, 2)
        XCTAssertLessThanOrEqual(provider.longestText, SearchQuery.maxQueryCharacters)
    }
}
