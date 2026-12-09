import XCTest
@testable import transcripted_mcp

/// Promise: when the embedding process does not answer a query, search
/// waits for it once and then pauses meaning search for a cool-down, saying
/// so (`mode_used` lexical, `semantic_ready` false, `status` not ready)
/// instead of waiting on every search, and never piles up queries nobody
/// waits for. With the model removed every reply is the word search's reply
/// and nothing is read from the meaning tables, while deleted and edited
/// captures still leave them. A passage the process refuses is tried again
/// later and counts as done only once embedded or given up on. `status` and
/// `search` always agree.
final class MeaningFailureTests: MeaningFixtureCase {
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

    private func pausingSettings() -> MeaningSearch.Settings {
        var settings = MeaningSearch.Settings()
        settings.queryTimeout = 0.2
        settings.queryCooldown = 30
        return settings
    }

    // MARK: - Query cool-down

    func testAnUnansweredQueryPausesMeaningSearchInsteadOfWaitingOnEverySearch() async throws {
        try writeLibrary()
        let clock = TestClock()
        let index = try makeMeaningIndex(settings: pausingSettings(), clock: clock)
        await indexMeaning(index)
        XCTAssertEqual(try status(index).semanticSearch, "ready")
        let lexical = try search(index, "pricing pushback", mode: .lexical)

        embedder.hangQueries(.untilCancelled)
        let first = try hybrid(index, "pricing pushback")
        XCTAssertEqual(first.modeUsed, "lexical")
        XCTAssertFalse(first.semanticReady)
        XCTAssertEqual(identities(first), identities(lexical))
        XCTAssertTrue(first.note?.contains("did not answer") == true, first.note ?? "no note")
        await eventually { [embedder] in embedder!.activeQueries == 0 }
        XCTAssertEqual(embedder.activeQueries, 0, "the query given up on was cancelled, not left running")

        let paused = try status(index)
        XCTAssertEqual(paused.semanticSearch, "unavailable")
        XCTAssertTrue(paused.semanticSearchDetail?.contains("paused") == true, paused.semanticSearchDetail ?? "")
        let asked = embedder.queries.count
        let second = try hybrid(index, "pricing pushback")
        XCTAssertEqual(embedder.queries.count, asked, "no search waits on the embedder during the pause")
        XCTAssertEqual(second.modeUsed, "lexical")
        XCTAssertFalse(second.semanticReady)
        XCTAssertTrue(second.note?.contains("paused") == true, second.note ?? "no note")

        clock.advance(31)
        XCTAssertEqual(try status(index).semanticSearch, "ready")
        let third = try hybrid(index, "pricing pushback")
        XCTAssertEqual(third.modeUsed, "hybrid")
        XCTAssertTrue(third.semanticReady)
    }

    func testAProcessThatIsStillStartingPausesMeaningSearchOnlyBriefly() async throws {
        try writeLibrary()
        let clock = TestClock()
        let index = try makeMeaningIndex(settings: pausingSettings(), clock: clock)
        await indexMeaning(index)

        embedder.setStartingQueries(true)
        let first = try hybrid(index, "pricing pushback")
        XCTAssertEqual(first.modeUsed, "lexical")
        XCTAssertFalse(first.semanticReady)
        let starting = try status(index)
        XCTAssertEqual(starting.semanticSearch, "unavailable")
        XCTAssertTrue(starting.semanticSearchDetail?.contains("starting") == true, starting.semanticSearchDetail ?? "")

        // The process is up a few seconds later: no half-minute pause.
        embedder.setStartingQueries(false)
        clock.advance(4)
        XCTAssertEqual(try status(index).semanticSearch, "ready")
        let second = try hybrid(index, "pricing pushback")
        XCTAssertEqual(second.modeUsed, "hybrid")
        XCTAssertTrue(second.semanticReady)
    }

    func testAQueryThatIgnoresCancellationBlocksNewQueriesUntilItEnds() async throws {
        try writeLibrary()
        let clock = TestClock()
        let index = try makeMeaningIndex(settings: pausingSettings(), clock: clock)
        await indexMeaning(index)

        embedder.hangQueries(.ignoringCancel)
        XCTAssertEqual(try hybrid(index, "flight").modeUsed, "lexical")
        clock.advance(31)
        // The first query is still running: a second is not stacked on it.
        let blocked = try hybrid(index, "flight")
        XCTAssertEqual(blocked.modeUsed, "lexical")
        XCTAssertEqual(embedder.queries.count, 1)
        XCTAssertEqual(try status(index).semanticSearch, "unavailable")

        embedder.releaseHang()
        await eventually { [embedder] in embedder!.activeQueries == 0 }
        clock.advance(31)
        XCTAssertEqual(try hybrid(index, "flight").modeUsed, "hybrid")
        XCTAssertEqual(embedder.queries.count, 2)
    }

    func testAQueryRightAfterAnAnsweredOneIsNotRefusedAsBusy() async throws {
        try writeLibrary()
        let clock = TestClock()
        let index = try makeMeaningIndex(clock: clock)
        await indexMeaning(index)
        let meaning = try XCTUnwrap(index.meaning)

        // Back-to-back queries, each started the moment the last one answers.
        // None may find the answered one still marked as running.
        // A refusal also pauses meaning search, so stop at the first one.
        for attempt in 1...300 where meaning.queryVector("pricing pushback \(attempt)") == nil {
            XCTFail("query \(attempt) was refused")
            break
        }
        XCTAssertEqual(embedder.queries.count, 300)
        XCTAssertEqual(try hybrid(index, "pricing pushback").modeUsed, "hybrid")
    }

    func testAFailedQueryAlsoPauses() async throws {
        try writeLibrary()
        let clock = TestClock()
        let index = try makeMeaningIndex(settings: pausingSettings(), clock: clock)
        await indexMeaning(index)
        embedder.setFailQueries(true)
        XCTAssertEqual(try hybrid(index, "flight").modeUsed, "lexical")
        embedder.setFailQueries(false)
        XCTAssertEqual(try hybrid(index, "flight").modeUsed, "lexical", "still inside the pause")
        XCTAssertEqual(embedder.queries.count, 1)
        clock.advance(31)
        XCTAssertEqual(try hybrid(index, "flight").modeUsed, "hybrid")
    }

    // MARK: - Model removed

    func testWithTheModelRemovedEveryReplyIsTheWordSearchsReply() async throws {
        try writeLibrary()
        let builder = try makeMeaningIndex()
        await indexMeaning(builder)

        embedder.setAvailability(.modelMissing)
        let helper = try makeMeaningIndex()
        for query in ["pricing pushback", "flight", "Zorblax budget", "what did we say about the tomato seedlings", "the the"] {
            let lexical = try search(helper, query, mode: .lexical)
            let hybrid = try hybrid(helper, query)
            XCTAssertEqual(try encoded(hybrid), try encoded(lexical), query)
            XCTAssertEqual(try status(helper).semanticSearch, "model_not_installed")
        }
        XCTAssertFalse(try XCTUnwrap(helper.meaning).hasLoadedSnapshot, "nothing is read from the meaning tables")
        XCTAssertTrue(embedder.queries.isEmpty)
        await helper.meaning?.waitUntilIdle()
    }

    func testWithTheModelRemovedDeletedAndEditedCapturesStillLeaveTheMeaningTables() async throws {
        try writeLibrary()
        let index = try makeMeaningIndex()
        await indexMeaning(index)
        XCTAssertGreaterThan(try storedPassages(containing: "balked"), 0)
        XCTAssertGreaterThan(try storedPassages(containing: "tomato"), 0)

        embedder.setAvailability(.modelMissing)
        try FileManager.default.removeItem(at: captureDir.appendingPathComponent("\(pricingMeeting).md"))
        try writeDictations(["Remember to book the flight to the offsite next week", "Water the basil before the greenhouse closes"])
        try reconcile(index)
        let result = await indexMeaning(index)
        XCTAssertEqual(result, .notReady)

        XCTAssertEqual(try storedPassages(containing: "balked"), 0, "a deleted capture's text leaves")
        XCTAssertEqual(try storedPassages(containing: "tomato"), 0, "an edited capture's old text leaves")
        XCTAssertEqual(try storedPassages(containing: "basil"), 0, "no new text is copied while the model is gone")
        XCTAssertEqual(try count("SELECT COUNT(*) FROM meaning_vectors"), try count("SELECT COUNT(DISTINCT hash) FROM meaning_passages"))
        XCTAssertTrue(embedder.embeddedDocuments.allSatisfy { !$0.text.contains("basil") })

        embedder.setAvailability(.ready)
        await indexMeaning(index)
        XCTAssertEqual(try storedPassages(containing: "basil"), 1)
        XCTAssertEqual(index.meaningState, .ready)
    }

    // MARK: - Status and search agree

    func testAfterAFailedPassStatusAndSearchTellTheSameStory() async throws {
        try writeLibrary()
        var settings = MeaningSearch.Settings()
        settings.batchSize = 1
        embedder.failDocuments(afterCalls: 1)
        let index = try makeMeaningIndex(settings: settings)
        let result = await indexMeaning(index)
        XCTAssertEqual(result, .failed)

        let payload = try status(index)
        XCTAssertEqual(payload.semanticSearch, "indexing", "some vectors exist and search uses them")
        XCTAssertEqual(payload.semanticProgress, "1/3")
        XCTAssertTrue(payload.semanticSearchDetail?.contains("stopped answering") == true, payload.semanticSearchDetail ?? "")
        let reply = try hybrid(index, "flight")
        XCTAssertEqual(reply.modeUsed, "hybrid")
        XCTAssertEqual(reply.semanticProgress, payload.semanticProgress)
    }

    // MARK: - Refused passages

    private let refusedText = "This one is far too long for the embedding process to take today"

    func testARefusedPassageIsTriedAgainLaterAndIsNotCountedAsDoneMeanwhile() async throws {
        // Two entries share the refused text, so they share one vector.
        try writeDictations(["Book the flight to the offsite next week", refusedText, refusedText, "Water the tomato seedlings before noon"])
        embedder.refuseDocuments(containing: "far too long")
        let clock = TestClock()
        let index = try makeMeaningIndex(clock: clock)
        let result = await indexMeaning(index)
        XCTAssertEqual(result, .complete)

        XCTAssertEqual(index.meaning?.snapshot()?.vectorCount, 2)
        XCTAssertEqual(index.meaningState, .indexing(done: 2, total: 4), "progress counts rows on both sides")
        XCTAssertEqual(try hybrid(index, "flight").modeUsed, "hybrid")

        // Too soon: the refused passage is not sent again yet.
        let calls = embedder.documentCalls.count
        await indexMeaning(index)
        XCTAssertEqual(embedder.documentCalls.count, calls)

        embedder.refuseDocuments(containing: nil)
        clock.advance(31)
        await indexMeaning(index)
        XCTAssertEqual(index.meaning?.snapshot()?.vectorCount, 4)
        XCTAssertEqual(index.meaningState, .ready)
    }

    func testAPassageRefusedEveryTimeIsGivenUpAndStatusSaysReady() async throws {
        try writeDictations(["Book the flight to the offsite next week", refusedText])
        embedder.refuseDocuments(containing: "far too long")
        let clock = TestClock()
        var settings = MeaningSearch.Settings()
        settings.refusalAttempts = 3
        let index = try makeMeaningIndex(settings: settings, clock: clock)

        for attempt in 1...3 {
            let result = await indexMeaning(index)
            XCTAssertEqual(result, .complete)
            XCTAssertEqual(index.meaningState, attempt < 3 ? .indexing(done: 1, total: 2) : .ready, "after try \(attempt)")
            clock.advance(31)
        }
        let calls = embedder.documentCalls.count
        await indexMeaning(index)
        XCTAssertEqual(embedder.documentCalls.count, calls, "a passage given up on is not tried again")
        XCTAssertEqual(try status(index).semanticSearch, "ready")
    }

    func testWhenTheProcessIsDownARefusalIsNotCounted() async throws {
        try writeDictations([refusedText])
        embedder.setFailDocuments(true)
        let index = try makeMeaningIndex()
        let result = await indexMeaning(index)
        XCTAssertEqual(result, .failed, "a lone failing document with a failing probe is the process, not the text")
        XCTAssertEqual(try count("SELECT COUNT(*) FROM meaning_refused"), 0)
    }
}
