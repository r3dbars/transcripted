import MCP
import XCTest
@testable import transcripted_mcp

private final class SilentAgentCaptureQueryTelemetry: AgentCaptureQueryTelemetryRecording {
    func track(_ observation: AgentCaptureQueryObservation) {}
}

/// Promises about what `search` reports: which mode ran, the word fallback
/// when no model is installed, and the JSON keys agents read.
final class SearchReplyContractTests: XCTestCase {
    private var tempDir: URL!
    private var captureDir: URL!
    private var indexDir: URL!

    /// Word match for "pricing".
    private let wordMatchMeeting = "Call_2026-03-20_10-00-00"
    /// Paraphrase of "pricing" with no shared word.
    private let paraphraseMeeting = "Call_2026-03-21_10-00-00"
    private let wordMatches: Set<String> = [
        "Call_2026-03-20_10-00-00",
        "dictation-20260407-091500-000",
        "dictation-20260407-091501-000",
    ]

    override func setUp() {
        super.setUp()
        tempDir = makeTempDir()
        captureDir = tempDir.appendingPathComponent("captures", isDirectory: true)
        indexDir = tempDir.appendingPathComponent("index", isDirectory: true)
        try! FileManager.default.createDirectory(at: captureDir, withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: indexDir, withIntermediateDirectories: true)
        AgentCaptureQueryTelemetryRuntime.recorder = SilentAgentCaptureQueryTelemetry()
        let emptyAppSupport = tempDir!
        AgentCaptureQueryTelemetryRuntime.buildIdentity = {
            .resolve(environment: [:], bundleInfo: nil, appSupportDirectory: emptyAppSupport)
        }
    }

    override func tearDown() {
        AgentCaptureQueryTelemetryRuntime.recorder = AgentCaptureQueryTelemetry.shared
        AgentCaptureQueryTelemetryRuntime.buildIdentity = { .resolve() }
        removeTempDir(tempDir)
        super.tearDown()
    }

    private func makeIndexedLibrary(embedder: ConceptEmbedder? = nil) throws -> TranscriptIndex {
        try writeFixture(
            makeFixtureJSON(date: "2026-03-20T10:00:00-0500", utterances: [
                ("system_0", 0, 5, "Priya said the pricing is final for the spring launch"),
            ]),
            filename: wordMatchMeeting, to: captureDir
        )
        try writeFixture(
            makeFixtureJSON(date: "2026-03-21T10:00:00-0500", utterances: [
                ("system_0", 0, 5, "Marcus thinks it is too expensive for their budget"),
            ]),
            filename: paraphraseMeeting, to: captureDir
        )
        try writeFixture(
            makeDictationDayJSON(entries: [
                ("dictation-20260407-091500-000", "2026-04-07T09:15:00-0500", "Note", "Send Dana the new pricing sheet", "Notes", "pasted"),
                ("dictation-20260407-091501-000", "2026-04-07T09:15:01-0500", "Note", "pricing page copy needs a pass", "Notes", "pasted"),
                ("dictation-20260407-091502-000", "2026-04-07T09:15:02-0500", "Note", "Pick up the kayak on Saturday", "Notes", "pasted"),
            ]),
            filename: "Dictations_2026-04-07", to: captureDir
        )
        let index = try embedder.map { try TranscriptIndex(indexDir: indexDir, embedder: $0) }
            ?? TranscriptIndex(indexDir: indexDir)
        try index.reconcile(meetingDirs: [captureDir], dictationDirs: [captureDir], writingDirs: [captureDir], updateEmbeddings: true)
        return index
    }

    private func search(_ index: TranscriptIndex, mode: SearchMode) throws -> ContextSearchResult {
        try index.searchContext(query: "pricing", speaker: nil, kind: .all, dateFrom: nil, dateTo: nil, maxItems: 10, mode: mode)
    }

    private func identities(_ result: ContextSearchResult) -> Set<String> {
        Set(result.results.map { $0.entryId ?? $0.filename })
    }

    func testHybridWithVectorsFindsTheParaphraseAndSaysWhatRan() async throws {
        let index = try makeIndexedLibrary(embedder: ConceptEmbedder())
        await index.meaning?.indexNow()

        let result = try search(index, mode: .hybrid)
        XCTAssertEqual(result.modeUsed, "hybrid")
        XCTAssertTrue(result.semanticReady)
        XCTAssertTrue(identities(result).isSuperset(of: wordMatches))
        let paraphrase = try XCTUnwrap(result.results.first { $0.filename == paraphraseMeeting })
        XCTAssertEqual(paraphrase.match, .meaning)
        XCTAssertEqual(result.results.first { $0.filename == wordMatchMeeting }?.match, .words)
    }

    func testNoEmbedderFallsBackToWordSearchAndSaysSo() throws {
        let index = try makeIndexedLibrary()
        XCTAssertEqual(index.meaningState.statusValue, "unavailable")

        for mode in [SearchMode.hybrid, .semantic] {
            let result = try search(index, mode: mode)
            XCTAssertEqual(result.modeUsed, "lexical", "mode \(mode)")
            XCTAssertFalse(result.semanticReady, "mode \(mode)")
            if mode == .semantic { XCTAssertTrue(result.note?.contains("unavailable") == true) }
            XCTAssertEqual(identities(result), wordMatches, "mode \(mode)")
        }
    }

    func testReplyHasEveryContractKeyAndEachResultIsLabeled() throws {
        let index = try makeIndexedLibrary()
        let result = try handleSearch(
            params: CallTool.Parameters(name: "search", arguments: [
                "query": .string("pricing"), "count": .int(2), "mode": .string("lexical"),
            ]),
            index: index, meetingDirs: [captureDir], dictationDirs: [captureDir], writingDirs: [captureDir]
        )
        XCTAssertNotEqual(result.isError, true)
        guard case .text(let text, _, _) = result.content.first else { return XCTFail("search reply was not text") }
        let reply = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])

        for key in ["mode_used", "semantic_ready", "match_quality", "query_terms", "missing_terms", "results", "total_items_matched", "truncated"] {
            XCTAssertNotNil(reply[key], "missing key \(key)")
        }
        XCTAssertEqual(reply["mode_used"] as? String, "lexical")
        XCTAssertEqual(reply["total_items_matched"] as? Int, 3)
        XCTAssertEqual(reply["truncated"] as? Bool, true)
        let results = try XCTUnwrap(reply["results"] as? [[String: Any]])
        XCTAssertEqual(results.count, 2)
        for item in results {
            let score = try XCTUnwrap(item["score"] as? Double, "result without score: \(item)")
            XCTAssertTrue((0...1).contains(score))
            XCTAssertEqual(item["match"] as? String, "words")
            XCTAssertNotNil(item["matched_terms"] as? [String])
        }
    }
}
