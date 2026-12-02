import XCTest
@testable import transcripted_mcp

/// Promise: search never returns a capture the word index no longer has, or
/// a capture's older text, from meaning passages, even while another helper
/// holds the embed lock or the first build is still running. Removals are
/// worked out from the passages themselves, so nothing is left behind after
/// a rules change, and a pass that sees the library change cuts passages
/// again before its next batch.
final class MeaningFreshnessTests: MeaningFixtureCase {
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

    func testDeletedAndEditedCapturesAreNotServedWhileAnotherHelperHoldsTheLock() async throws {
        try writeLibrary()
        var settings = MeaningSearch.Settings()
        settings.lockRetryDelay = 0.01
        let index = try makeMeaningIndex(settings: settings)
        await indexMeaning(index)
        XCTAssertTrue(identities(try hybrid(index, "pricing pushback")).contains(pricingMeeting))

        let held = try XCTUnwrap(EmbedLockHolder(indexDir: indexDir))
        try FileManager.default.removeItem(at: captureDir.appendingPathComponent("\(pricingMeeting).md"))
        try writeDictations(["Remember to book the flight to the offsite next week", "Water the basil seedlings before the greenhouse closes"])
        try reconcile(index)
        XCTAssertGreaterThan(try storedPassages(containing: "balked"), 0, "the stale passages are still on disk")

        let gone = try hybrid(index, "pricing pushback")
        XCTAssertFalse(identities(gone).contains(pricingMeeting), "a deleted capture is never returned")
        for item in gone.results {
            XCTAssertTrue(Set(item.matchedTerms ?? []).isDisjoint(with: gone.missingTerms), "a term is never both matched and missing")
        }
        let edited = try hybrid(index, "seedlings greenhouse")
        let snippets = edited.results.flatMap { $0.snippets.map(\.text) }
        XCTAssertFalse(snippets.contains { $0.contains("tomato") }, "an edited capture never shows its old text: \(snippets)")
        XCTAssertTrue(snippets.contains { $0.contains("basil") }, "it is found by its words meanwhile")

        held.release()
        index.meaning?.noteActivity()
        await index.meaning?.waitUntilIdle()
        XCTAssertEqual(try storedPassages(containing: "balked"), 0)
        XCTAssertEqual(try storedPassages(containing: "tomato"), 0)
        let fresh = try hybrid(index, "seedlings greenhouse")
        XCTAssertNotNil(fresh.results.first { $0.snippets.contains { $0.text.contains("basil") } }?.similarity, "ranked by meaning again")
    }

    func testPassagesWithNoStampRowAreRemovedWhenTheirCaptureGoes() async throws {
        try writeLibrary()
        let index = try makeMeaningIndex()
        await indexMeaning(index)

        // As an earlier rules change did: the stamps go, the passages stay.
        try execute("DELETE FROM meaning_files WHERE filename = '\(pricingMeeting)'")
        try FileManager.default.removeItem(at: captureDir.appendingPathComponent("\(pricingMeeting).md"))
        try reconcile(index)
        await indexMeaning(index)
        XCTAssertEqual(try storedPassages(containing: "balked"), 0)
        XCTAssertEqual(try count("SELECT COUNT(*) FROM meaning_passages WHERE filename = '\(pricingMeeting)'"), 0)
    }

    func testARulesChangeCutsEveryPassageAgainAndLeavesNothingBehind() async throws {
        try writeLibrary()
        let index = try makeMeaningIndex()
        await indexMeaning(index)
        let passages = try count("SELECT COUNT(*) FROM meaning_passages")

        try execute("UPDATE meaning_meta SET value = '1' WHERE key = 'rules'")
        try FileManager.default.removeItem(at: captureDir.appendingPathComponent("\(pricingMeeting).md"))
        try reconcile(index)
        await indexMeaning(index)
        XCTAssertEqual(try count("SELECT COUNT(*) FROM meaning_passages"), passages - 1)
        XCTAssertEqual(try count("SELECT COUNT(*) FROM meaning_texts"), passages - 1)
        XCTAssertEqual(try storedPassages(containing: "balked"), 0)
        XCTAssertEqual(index.meaningState, .ready)
    }

    func testALibraryChangeDuringAPassIsPickedUpBeforeTheNextBatch() async throws {
        try writeTalk(pricingMeeting, date: "2026-05-04T10:00:00-0500", ["Honestly the client balked at the cost of the annual plan"])
        try writeDictations(["Remember to book the flight to the offsite next week", "Water the tomato seedlings before noon"])
        try writeDictations(["Ask the recruiter about the second interview slot", "Send the candidate the offer letter draft"], date: "2026-04-01")
        var settings = MeaningSearch.Settings()
        settings.batchSize = 1
        let index = try makeMeaningIndex(settings: settings)
        let captureDir = self.captureDir!
        embedder.onDocumentCall { call in
            guard call == 1 else { return }
            // While the first batch embeds: one day is deleted, one is added.
            try? FileManager.default.removeItem(at: captureDir.appendingPathComponent("Dictations_2026-04-01.md"))
            try? self.writeDictations(["Draft the hiring plan for the new team"], date: "2026-06-01")
            try? self.reconcile(index)
        }
        let result = await indexMeaning(index)
        XCTAssertEqual(result, .complete)

        let sent = embedder.embeddedDocuments.map(\.text)
        XCTAssertFalse(sent.contains { $0.contains("recruiter") || $0.contains("offer letter") }, "the deleted day is never embedded: \(sent)")
        XCTAssertTrue(sent.contains("Draft the hiring plan for the new team"), "the added day is embedded in the same pass")
        XCTAssertEqual(try count("SELECT COUNT(*) FROM meaning_passages WHERE filename = 'Dictations_2026-04-01'"), 0)
        XCTAssertEqual(index.meaningState, .ready)
    }

    func testTheFirstPassDropsTheOldSentenceVectorTables() async throws {
        try writeLibrary()
        let index = try makeMeaningIndex()
        try execute("""
            CREATE TABLE utterance_vectors (rowid INTEGER PRIMARY KEY, vec BLOB NOT NULL);
            CREATE TABLE embedding_cache (key BLOB PRIMARY KEY, vec BLOB NOT NULL, last_used INTEGER NOT NULL) WITHOUT ROWID;
            """)
        await indexMeaning(index)
        XCTAssertEqual(try count("SELECT COUNT(*) FROM sqlite_master WHERE name IN ('utterance_vectors', 'embedding_cache')"), 0)
    }
}
