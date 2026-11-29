import MCP
import XCTest
@testable import transcripted_mcp

private final class SilentAgentCaptureQueryTelemetry: AgentCaptureQueryTelemetryRecording {
    private(set) var observations: [AgentCaptureQueryObservation] = []
    func track(_ observation: AgentCaptureQueryObservation) {
        observations.append(observation)
    }
}

/// Promises about what `search` reports: which mode ran, whether meaning
/// search was ready, and the shape of the JSON reply agents read.
final class SearchReplyContractTests: XCTestCase {
    private var tempDir: URL!
    private var captureDir: URL!
    private var indexDir: URL!
    private var telemetry: SilentAgentCaptureQueryTelemetry!

    /// Word match for "pricing".
    private let wordMatchMeeting = "Call_2026-03-20_10-00-00"
    /// Paraphrase of "pricing" with no shared word.
    private let paraphraseMeeting = "Call_2026-03-21_10-00-00"

    override func setUp() {
        super.setUp()
        tempDir = makeTempDir()
        captureDir = tempDir.appendingPathComponent("captures", isDirectory: true)
        indexDir = tempDir.appendingPathComponent("index", isDirectory: true)
        try! FileManager.default.createDirectory(at: captureDir, withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: indexDir, withIntermediateDirectories: true)
        telemetry = SilentAgentCaptureQueryTelemetry()
        AgentCaptureQueryTelemetryRuntime.recorder = telemetry
        let emptyAppSupport = tempDir!
        AgentCaptureQueryTelemetryRuntime.buildIdentity = {
            .resolve(environment: [:], bundleInfo: nil, appSupportDirectory: emptyAppSupport)
        }
    }

    override func tearDown() {
        AgentCaptureQueryTelemetryRuntime.recorder = AgentCaptureQueryTelemetry.shared
        AgentCaptureQueryTelemetryRuntime.buildIdentity = { .resolve() }
        telemetry = nil
        removeTempDir(tempDir)
        tempDir = nil
        captureDir = nil
        indexDir = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func writePricingLibrary() throws {
        try writeFixture(
            makeFixtureJSON(date: "2026-03-20T10:00:00-0500", utterances: [
                ("system_0", 0, 5, "Priya said the pricing is final for the spring launch"),
            ]),
            filename: wordMatchMeeting,
            to: captureDir
        )
        try writeFixture(
            makeFixtureJSON(date: "2026-03-21T10:00:00-0500", utterances: [
                ("system_0", 0, 5, "Marcus thinks it is too expensive for their budget"),
            ]),
            filename: paraphraseMeeting,
            to: captureDir
        )
        try writeFixture(
            makeDictationDayJSON(entries: [
                ("dictation-20260407-091500-000", "2026-04-07T09:15:00-0500", "Note", "Send Dana the new pricing sheet", "Notes", "pasted"),
                ("dictation-20260407-091501-000", "2026-04-07T09:15:01-0500", "Note", "pricing page copy needs a pass", "Notes", "pasted"),
                ("dictation-20260407-091502-000", "2026-04-07T09:15:02-0500", "Note", "Pick up the kayak on Saturday", "Notes", "pasted"),
            ]),
            filename: "Dictations_2026-04-07",
            to: captureDir
        )
    }

    private func reconcile(_ index: TranscriptIndex, updateEmbeddings: Bool = true) throws {
        try index.reconcile(
            meetingDirs: [captureDir],
            dictationDirs: [captureDir],
            writingDirs: [captureDir],
            updateEmbeddings: updateEmbeddings
        )
    }

    private func search(_ index: TranscriptIndex, _ query: String, mode: SearchMode) throws -> ContextSearchResult {
        try index.searchContext(query: query, speaker: nil, kind: .all, dateFrom: nil, dateTo: nil, maxItems: 10, mode: mode)
    }

    private func identities(_ groups: [ContextSearchGroup]) -> [String] {
        groups.map { $0.entryId ?? $0.filename }
    }

    private let wordMatches: Set<String> = [
        "Call_2026-03-20_10-00-00",
        "dictation-20260407-091500-000",
        "dictation-20260407-091501-000",
    ]

    private func callSearch(_ index: TranscriptIndex, _ arguments: [String: Value]) throws -> [String: Any] {
        let result = try handleSearch(
            params: CallTool.Parameters(name: "search", arguments: arguments),
            index: index,
            meetingDirs: [captureDir],
            dictationDirs: [captureDir],
            writingDirs: [captureDir]
        )
        XCTAssertNotEqual(result.isError, true)
        guard case .text(let text, _, _) = result.content.first else {
            XCTFail("search reply was not text")
            return [:]
        }
        let object = try JSONSerialization.jsonObject(with: Data(text.utf8))
        return try XCTUnwrap(object as? [String: Any], "search reply was not a JSON object: \(text)")
    }

    // MARK: - 18. Hybrid ranks by meaning once vectors exist

    func testHybridWithVectorsRanksTheParaphraseIntoResultsAndSaysWhatRan() async throws {
        try writePricingLibrary()
        let index = try TranscriptIndex(indexDir: indexDir, embedder: ConceptEmbedder())
        try reconcile(index)
        await index.meaning?.indexNow()

        let result = try search(index, "pricing", mode: .hybrid)
        XCTAssertEqual(result.modeUsed, "hybrid")
        XCTAssertTrue(result.semanticReady)
        let found = Set(identities(result.results))
        XCTAssertTrue(found.isSuperset(of: wordMatches), "word matches stay: \(found)")
        XCTAssertTrue(found.contains(paraphraseMeeting), "the paraphrase is found by meaning")
        let paraphrase = try XCTUnwrap(result.results.first { $0.filename == paraphraseMeeting })
        XCTAssertEqual(paraphrase.match, .meaning)
        XCTAssertNotNil(paraphrase.similarity)
        let wordHit = try XCTUnwrap(result.results.first { $0.filename == wordMatchMeeting })
        XCTAssertEqual(wordHit.match, .words)
    }

    // MARK: - 19. Semantic mode returns meaning matches

    func testSemanticModeReturnsMeaningMatchesLabeledMeaning() async throws {
        try writePricingLibrary()
        let index = try TranscriptIndex(indexDir: indexDir, embedder: ConceptEmbedder())
        try reconcile(index)
        await index.meaning?.indexNow()

        let result = try search(index, "pricing", mode: .semantic)
        XCTAssertEqual(result.modeUsed, "semantic")
        XCTAssertTrue(identities(result.results).contains(paraphraseMeeting), "the paraphrase should be found by meaning")
        for group in result.results {
            XCTAssertEqual(group.match, .meaning)
        }
    }

    // MARK: - 20. Before indexing, hybrid is the word search

    func testBeforeAnyVectorsHybridReturnsTheWordSearchAndSaysMeaningIsNotReady() async throws {
        try writePricingLibrary()
        var settings = MeaningSearch.Settings()
        settings.lockRetryDelay = 0.01
        let index = try TranscriptIndex(indexDir: indexDir, embedder: ConceptEmbedder(), meaningSettings: settings)
        try MCPStartupIndexing.prepareForAttach(
            index: index,
            meetingDirs: [captureDir],
            dictationDirs: [captureDir],
            writingDirs: [captureDir]
        )

        // Another helper holds the embed lock, so nothing is indexed yet.
        let held = try XCTUnwrap(EmbedLockHolder(indexDir: indexDir))
        let cold = try search(index, "pricing", mode: .hybrid)
        let lexical = try search(index, "pricing", mode: .lexical)
        XCTAssertEqual(cold.modeUsed, "lexical")
        XCTAssertFalse(cold.semanticReady)
        XCTAssertEqual(identities(cold.results), identities(lexical.results))
        XCTAssertEqual(cold.matchQuality, lexical.matchQuality)
        let coldMeaning = try search(index, "pricing", mode: .semantic)
        XCTAssertEqual(coldMeaning.modeUsed, "lexical")
        XCTAssertTrue(coldMeaning.note?.contains("indexed") == true, coldMeaning.note ?? "no note")

        held.release()
        await index.meaning?.waitUntilIdle()
        let warm = try search(index, "pricing", mode: .hybrid)
        XCTAssertEqual(warm.modeUsed, "hybrid")
        XCTAssertTrue(warm.semanticReady)
        XCTAssertEqual(try search(index, "pricing", mode: .lexical).results.map(\.filename), lexical.results.map(\.filename),
                       "lexical mode does not change once vectors exist")
    }

    // MARK: - 21. No embedding backend

    func testUnusableBackendFallsBackToWordSearchAndSaysSo() throws {
        try writePricingLibrary()
        let embedder = ConceptEmbedder()
        embedder.setAvailability(.programMissing)
        let index = try TranscriptIndex(indexDir: indexDir, embedder: embedder)
        try reconcile(index)
        XCTAssertEqual(index.meaningState.statusValue, "unavailable")

        for mode in [SearchMode.hybrid, .semantic] {
            let result = try search(index, "pricing", mode: mode)
            XCTAssertEqual(result.modeUsed, "lexical", "mode \(mode)")
            XCTAssertFalse(result.semanticReady, "mode \(mode)")
            if mode == .semantic { XCTAssertTrue(result.note?.contains("unavailable") == true, "mode \(mode)") }
            XCTAssertEqual(Set(identities(result.results)), wordMatches, "mode \(mode)")
        }
        XCTAssertTrue(embedder.embeddedDocuments.isEmpty, "nothing is embedded while the backend is unusable")
    }

    func testNoEmbedderFallsBackToWordSearchAndSaysSo() throws {
        try writePricingLibrary()
        let index = try TranscriptIndex(indexDir: indexDir)
        try reconcile(index)
        XCTAssertEqual(index.meaningState.statusValue, "unavailable")

        for mode in [SearchMode.hybrid, .semantic] {
            let result = try search(index, "pricing", mode: mode)
            XCTAssertEqual(result.modeUsed, "lexical", "mode \(mode)")
            XCTAssertFalse(result.semanticReady, "mode \(mode)")
            if mode == .semantic { XCTAssertTrue(result.note?.contains("unavailable") == true, "mode \(mode)") }
            XCTAssertEqual(Set(identities(result.results)), wordMatches, "mode \(mode)")
        }
    }

    // MARK: - 23. Empty reply keeps today's fields

    func testEmptyReplyKeepsDirectoriesCountsAndHintNextToTheNewFields() throws {
        try writePricingLibrary()
        let index = try TranscriptIndex(indexDir: indexDir)
        try reconcile(index)

        let reply = try callSearch(index, ["query": .string("zorvex quimblat"), "mode": .string("lexical")])

        XCTAssertEqual(reply["searched_directories"] as? [String], [captureDir.path])
        XCTAssertEqual(reply["indexed_meetings"] as? Int, 2)
        XCTAssertEqual(reply["indexed_dictation_days"] as? Int, 1)
        XCTAssertEqual(reply["indexed_writing_days"] as? Int, 0)
        let hint = try XCTUnwrap(reply["hint"] as? String)
        XCTAssertTrue(hint.lowercased().contains("not proof"), "hint: \(hint)")

        XCTAssertEqual((reply["results"] as? [Any])?.count, 0)
        XCTAssertEqual(reply["match_quality"] as? String, "none")
        XCTAssertEqual(Set(reply["query_terms"] as? [String] ?? []), ["zorvex", "quimblat"])
        XCTAssertEqual(Set(reply["missing_terms"] as? [String] ?? []), ["zorvex", "quimblat"])
        XCTAssertEqual(reply["mode_used"] as? String, "lexical")
        XCTAssertNotNil(reply["semantic_ready"] as? Bool)
    }

    // MARK: - 24. Non-empty reply has every contract key

    func testNonEmptyReplyHasEveryContractKeyAndEachResultIsLabeled() throws {
        try writePricingLibrary()
        let index = try TranscriptIndex(indexDir: indexDir)
        try reconcile(index)

        let reply = try callSearch(index, [
            "query": .string("pricing"),
            "count": .int(2),
            "mode": .string("lexical"),
        ])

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
            XCTAssertNotNil(item["matched_terms"] as? [String], "result without matched_terms: \(item)")
        }
    }
}
