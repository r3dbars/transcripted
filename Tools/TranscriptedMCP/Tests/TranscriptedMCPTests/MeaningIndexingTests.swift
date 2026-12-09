import MCP
import XCTest
@testable import transcripted_mcp

/// Promise: the meaning index starts on the first tool call, never at
/// process start; embeds in batches of at most 32; keeps vectors for text
/// that did not change; re-embeds when the embedder's identity changes;
/// forgets deleted captures; and when embedding fails it backs off while
/// search keeps working on words.
final class MeaningIndexingTests: MeaningFixtureCase {
    private let pricingMeeting = "Call_2026-05-04_10-00-00"

    private func writeLibrary() throws {
        try writeTalk(pricingMeeting, date: "2026-05-04T10:00:00-0500", [
            "Honestly the client balked at the cost of the annual plan",
            "Then we should look at a cheaper tier before they walk",
        ])
        try writeDictations([
            "Remember to book the flight to the offsite next week",
            "Water the tomato seedlings before the greenhouse closes",
        ])
    }

    private func vectorCount(_ index: TranscriptIndex) -> Int {
        index.meaning?.snapshot()?.vectorCount ?? 0
    }

    func testNothingIsEmbeddedUntilASemanticSearchRuns() async throws {
        try writeLibrary()
        let index = try makeMeaningIndex()
        // The word index is built and the watcher could fire; still nothing.
        try reconcile(index)
        XCTAssertTrue(embedder.documentCalls.isEmpty)
        XCTAssertNil(index.meaning?.store.generation(), "no meaning tables before semantic search")

        // Non-search and lexical-only calls must never wake the embedding model.
        _ = call(index, "list_meetings")
        _ = call(index, "status")
        _ = try search(index, "flight", mode: .lexical)
        await index.meaning?.waitUntilIdle()
        XCTAssertTrue(embedder.documentCalls.isEmpty, "non-search and lexical calls never boot embeddings")

        _ = try hybrid(index, "pricing pushback")
        await index.meaning?.waitUntilIdle()
        XCTAssertEqual(embedder.embeddedDocuments.count, 3, "one meeting window and two entries")
        XCTAssertEqual(index.meaningState, .ready)

        // Periodic watcher tick on a clean index does no extra embedding.
        let callsBeforeTick = embedder.documentCalls.count
        index.meaning?.notePeriodicTick()
        await index.meaning?.waitUntilIdle()
        XCTAssertEqual(embedder.documentCalls.count, callsBeforeTick)
    }

    func testEveryPassageIsEmbeddedOnceInBatchesOfAtMostThirtyTwo() async throws {
        try writeDictations((0..<40).map { "Dictated note number \($0) about the hiring candidate pipeline" })
        let index = try makeMeaningIndex()
        let result = await indexMeaning(index)

        XCTAssertEqual(result, .complete)
        XCTAssertEqual(embedder.documentCalls.map(\.count), [32, 8])
        XCTAssertEqual(Set(embedder.embeddedDocuments.map(\.text)).count, 40)
        XCTAssertEqual(vectorCount(index), 40)
        XCTAssertEqual(index.meaningState, .ready)

        await indexMeaning(index)
        XCTAssertEqual(embedder.documentCalls.count, 2, "a second pass finds nothing to do")
    }

    func testAnEntryAddedToADayEmbedsOnlyThatEntry() async throws {
        let notes = ["Book the flight to the offsite next week", "Water the tomato seedlings before noon"]
        try writeDictations(notes)
        let index = try makeMeaningIndex()
        await indexMeaning(index)
        XCTAssertEqual(embedder.embeddedDocuments.count, 2)

        // The whole day file is rewritten, as the app does on a new entry.
        try writeDictations(notes + ["Send the recruiter the interview feedback"])
        try reconcile(index)
        await indexMeaning(index)
        XCTAssertEqual(embedder.embeddedDocuments.count, 3)
        XCTAssertEqual(embedder.embeddedDocuments.last?.text, "Send the recruiter the interview feedback")
        XCTAssertEqual(vectorCount(index), 3)
    }

    func testADeletedCaptureLosesItsPassagesAndVectors() async throws {
        try writeLibrary()
        let index = try makeMeaningIndex()
        await indexMeaning(index)
        XCTAssertTrue(identities(try hybrid(index, "pricing pushback")).contains(pricingMeeting))

        try FileManager.default.removeItem(at: captureDir.appendingPathComponent("\(pricingMeeting).md"))
        try reconcile(index)
        await indexMeaning(index)

        let snapshot = try XCTUnwrap(index.meaning?.snapshot())
        XCTAssertFalse(snapshot.items.contains { $0.filename == pricingMeeting })
        XCTAssertEqual(snapshot.vectorCount, 2)
        XCTAssertEqual(try storedPassages(containing: "balked"), 0, "its text leaves the meaning tables")
        XCTAssertEqual(try count("SELECT COUNT(*) FROM meaning_vectors"), 2, "and its vector")
        XCTAssertFalse(identities(try hybrid(index, "pricing pushback")).contains(pricingMeeting))
    }

    func testADeletedCaptureLeavesTheMeaningTablesBeforeAnySemanticSearch() async throws {
        try writeLibrary()
        let first = try makeMeaningIndex()
        await indexMeaning(first)
        XCTAssertGreaterThan(try storedPassages(containing: "balked"), 0)

        // Another helper that has only answered word searches so far.
        let quiet = ConceptEmbedder()
        let second = try makeMeaningIndex(embedder: quiet)
        try FileManager.default.removeItem(at: captureDir.appendingPathComponent("\(pricingMeeting).md"))
        try reconcile(second)
        await second.meaning?.waitUntilIdle()

        XCTAssertEqual(try storedPassages(containing: "balked"), 0, "a deleted capture's text leaves right away")
        XCTAssertTrue(quiet.documentCalls.isEmpty, "dropping text never starts the embedder")
        XCTAssertGreaterThan(try storedPassages(containing: "seedlings"), 0, "other captures keep their passages")
    }

    func testADifferentEmbedderIdentityReEmbedsEverything() async throws {
        try writeLibrary()
        let first = try makeMeaningIndex()
        await indexMeaning(first)
        XCTAssertEqual(embedder.embeddedDocuments.count, 3)

        // An update ships another model: a new helper with a new identity.
        let other = ConceptEmbedder(model: "concept-test-2")
        let second = try makeMeaningIndex(embedder: other)
        XCTAssertEqual(second.meaningState.statusValue, "indexing", "old vectors do not count for the new identity")
        await indexMeaning(second)
        XCTAssertEqual(other.embeddedDocuments.count, 3)
        XCTAssertEqual(second.meaningState, .ready)
        XCTAssertEqual(try hybrid(second, "pricing pushback").modeUsed, "hybrid")
    }

    func testAFailedPassBacksOffAndSearchStaysOnWords() async throws {
        try writeLibrary()
        let clock = TestClock()
        var settings = MeaningSearch.Settings()
        settings.retryBase = 60
        let index = try makeMeaningIndex(settings: settings, clock: clock)
        embedder.setFailDocuments(true)

        index.meaning?.noteActivity()
        await index.meaning?.waitUntilIdle()
        guard case .unavailable(let reason) = index.meaningState else {
            return XCTFail("expected unavailable, got \(index.meaningState)")
        }
        XCTAssertFalse(reason.isEmpty)

        let lexical = try search(index, "flight", mode: .lexical)
        let fallback = try hybrid(index, "flight")
        XCTAssertEqual(fallback.modeUsed, "lexical")
        XCTAssertFalse(fallback.semanticReady)
        XCTAssertEqual(identities(fallback), identities(lexical))

        // Inside the back-off window a tool call does not retry.
        embedder.setFailDocuments(false)
        clock.advance(30)
        index.meaning?.noteActivity()
        await index.meaning?.waitUntilIdle()
        XCTAssertTrue(embedder.documentCalls.isEmpty)

        clock.advance(31)
        index.meaning?.noteActivity()
        await index.meaning?.waitUntilIdle()
        XCTAssertEqual(index.meaningState, .ready)
        XCTAssertEqual(try hybrid(index, "flight").modeUsed, "hybrid")
    }

    func testASecondHelperReusesTheFirstHelpersVectorsAndWaitsForItsLock() async throws {
        try writeLibrary()
        let first = try makeMeaningIndex()
        await indexMeaning(first)

        let otherEmbedder = ConceptEmbedder()
        var settings = MeaningSearch.Settings()
        settings.lockRetryDelay = 0.01
        let second = try makeMeaningIndex(embedder: otherEmbedder, settings: settings)
        XCTAssertEqual(second.meaningState, .ready, "the shared tables say so before this helper does any work")
        XCTAssertEqual(try hybrid(second, "pricing pushback").modeUsed, "hybrid")
        await second.meaning?.waitUntilIdle()
        XCTAssertTrue(otherEmbedder.documentCalls.isEmpty, "nothing is embedded twice")

        // While another helper holds the lock, a pass leaves the work to it.
        let held = try XCTUnwrap(EmbedLockHolder(indexDir: indexDir))
        try writeDictations(["Draft the offer letter for the new candidate today"], date: "2026-05-05")
        try reconcile(second)
        let busy = await second.meaning?.indexNow()
        XCTAssertEqual(busy, .lockBusy)
        XCTAssertTrue(otherEmbedder.documentCalls.isEmpty)

        // The background pass retries and picks the work up once it frees.
        held.release()
        await second.meaning?.waitUntilIdle()
        XCTAssertEqual(otherEmbedder.embeddedDocuments.map(\.text), ["Draft the offer letter for the new candidate today"])
        XCTAssertEqual(second.meaningState, .ready)
    }

    func testAMissingModelIsNotedWhenASearchWantsItAndNothingIsIndexed() async throws {
        try writeLibrary()
        embedder.setAvailability(.modelMissing)
        let index = try makeMeaningIndex()

        let lexical = try search(index, "flight", mode: .lexical)
        XCTAssertEqual(embedder.wantedNotes, 0, "a lexical search does not want the model")
        let reply = try hybrid(index, "flight")
        XCTAssertEqual(embedder.wantedNotes, 1)
        XCTAssertEqual(reply.modeUsed, "lexical")
        XCTAssertNil(reply.note, "a missing model is explained by status, not in every reply")
        XCTAssertEqual(identities(reply), identities(lexical))

        await index.meaning?.waitUntilIdle()
        XCTAssertTrue(embedder.documentCalls.isEmpty)
        XCTAssertEqual(index.meaningState, .modelMissing)
    }

    func testOnlyTheSummaryPromptCarriesTheMeetingsRealTitle() async throws {
        try writeFixture(
            makeMeetingWithAutoSummary(date: "2026-04-18", decisions: ["Hold the spring price"]),
            filename: "2026-04-18 Meeting at 9 15 AM",
            to: captureDir
        )
        try writeTalk("2026-04-19 Meeting at 3 21 PM", date: "2026-04-19T15:21:00-0500", [
            "We keep going back and forth on the budget for travel",
        ])
        let titles: [String: String] = [
            "2026-04-18 Meeting at 9 15 AM": "Spring pricing decision",
            "2026-04-19 Meeting at 3 21 PM": "Meeting at 3:21 PM",
        ]
        let index = try makeMeaningIndex(meetingTitle: { titles[$0] })
        await indexMeaning(index)

        let sent = embedder.embeddedDocuments
        XCTAssertFalse(sent.isEmpty)
        XCTAssertFalse(sent.contains { $0.title == "Meeting at 3:21 PM" }, "a clock title never reaches the model")
        let titled = sent.filter { $0.title != nil }
        XCTAssertTrue(titled.allSatisfy { $0.title == "Spring pricing decision" })
        XCTAssertEqual(
            try count("SELECT COUNT(*) FROM meaning_texts t JOIN meaning_passages p ON p.id = t.id WHERE t.title IS NOT NULL AND p.is_summary = 0"), 0,
            "only a summary passage carries the title"
        )
    }

    func testTheEmbedderNeverSeesMoreThanTheQueryCap() async throws {
        try writeLibrary()
        let index = try makeMeaningIndex()
        await indexMeaning(index)
        let huge = String(repeating: "pricing budget forecast ", count: 1_000)
        XCTAssertGreaterThan(huge.count, SearchQuery.maxQueryCharacters)

        _ = try hybrid(index, huge)
        let longest = embedder.queries.map(\.count).max() ?? 0
        XCTAssertGreaterThan(longest, 0)
        XCTAssertLessThanOrEqual(longest, SearchQuery.maxQueryCharacters)
    }

    func testIdlePeriodicTickEvictsCachedSnapshotAndReloadsSeamlesslyOnNextSearch() async throws {
        try writeLibrary()
        let clock = TestClock()
        var settings = MeaningSearch.Settings()
        settings.idleEvictSeconds = 60
        let index = try makeMeaningIndex(settings: settings, clock: clock)
        await indexMeaning(index)
        let meaning = try XCTUnwrap(index.meaning)

        let before = try hybrid(index, "pricing pushback")
        XCTAssertEqual(before.modeUsed, "hybrid")
        XCTAssertTrue(meaning.hasLoadedSnapshot)

        // Before idle threshold, periodic tick keeps the snapshot warm.
        clock.advance(30)
        meaning.notePeriodicTick()
        XCTAssertTrue(meaning.hasLoadedSnapshot)

        // Past idle threshold, periodic tick drops the cached vector matrix.
        clock.advance(31)
        meaning.notePeriodicTick()
        XCTAssertFalse(meaning.hasLoadedSnapshot)

        // Next search reloads transparently with identical results.
        let after = try hybrid(index, "pricing pushback")
        XCTAssertTrue(meaning.hasLoadedSnapshot)
        XCTAssertEqual(try encoded(after), try encoded(before))
    }

    func testStatusReadsDoNotKeepAnIdleSnapshotFromBeingEvicted() async throws {
        try writeLibrary()
        let clock = TestClock()
        var settings = MeaningSearch.Settings()
        settings.idleEvictSeconds = 60
        let index = try makeMeaningIndex(settings: settings, clock: clock)
        await indexMeaning(index)
        let meaning = try XCTUnwrap(index.meaning)

        _ = try hybrid(index, "pricing pushback")
        XCTAssertTrue(meaning.hasLoadedSnapshot)

        // A status poll and a finished indexing pass are not searches.
        clock.advance(30)
        XCTAssertEqual(meaning.state(), .ready)
        await indexMeaning(index)
        clock.advance(31)
        meaning.notePeriodicTick()
        XCTAssertFalse(meaning.hasLoadedSnapshot, "60 s after the last search the matrix is dropped")

        // A search does count: the snapshot stays warm inside the window.
        _ = try hybrid(index, "pricing pushback")
        clock.advance(30)
        meaning.notePeriodicTick()
        XCTAssertTrue(meaning.hasLoadedSnapshot)
    }

    func testMultiBlockSnapshotDotsMatchScalarDotProductsAcrossBlockBoundary() {
        let dims = 8
        let rows = MeaningSnapshot.blockRows + 137
        var snapshot = MeaningSnapshot(epoch: "e1", identityKey: "k1", dimensions: dims)
        var expected: [Float] = []
        let query: [Float] = (0..<dims).map { Float($0 + 1) * 0.1 }
        for r in 0..<rows {
            let v: [Float] = (0..<dims).map { Float((r + $0) % 11) * 0.05 }
            let blob = VectorMath.blob(from: v)
            var hash = Data(repeating: 0, count: 8)
            withUnsafeBytes(of: Int64(r)) { hash = Data($0) }
            blob.withUnsafeBytes { raw in
                snapshot.addVector(hash: hash, bytes: raw.baseAddress, count: blob.count, seq: Int64(r + 1))
            }
            expected.append(VectorMath.dot(v, query))
        }
        XCTAssertEqual(snapshot.blocks.count, 2)
        let actual = snapshot.dots(query)
        XCTAssertEqual(actual.count, rows)
        for i in 0..<rows {
            XCTAssertEqual(actual[i], expected[i], accuracy: 1e-4)
        }
    }
}
