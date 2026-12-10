import XCTest
@testable import transcripted_mcp

/// Promise: searches an agent sends at the same time each get meaning
/// search. While one query is with the embedder, the others wait their turn
/// (a bounded number of them, for a bounded time) instead of being refused,
/// and waiting is never reported as the embedder failing: no pause, no
/// "did not answer" note, `status` stays ready. A real failure still pauses
/// meaning search, and the searches waiting behind it do not each ask again.
final class MeaningParallelQueryTests: MeaningFixtureCase {
    private func writeLibrary() throws {
        try writeTalk("Call_2026-05-04_10-00-00", date: "2026-05-04T10:00:00-0500", [
            "Honestly the client balked at the cost of the annual plan",
            "Then we should look at a cheaper tier before they walk",
        ])
        try writeDictations([
            "Remember to book the flight to the offsite next week",
            "Water the tomato seedlings before the greenhouse closes",
        ])
    }

    /// A long query timeout, so a slow test machine never turns a held query
    /// into a timeout; every hold here ends with `releaseHang()`.
    private func patientSettings(maxWaiting: Int? = nil) -> MeaningSearch.Settings {
        var settings = MeaningSearch.Settings()
        settings.queryTimeout = 60
        settings.queryCooldown = 30
        if let maxWaiting { settings.maxWaitingQueries = maxWaiting }
        return settings
    }

    /// Runs every query as a hybrid search at once, each on its own thread.
    private func searchAtOnce(_ index: TranscriptIndex, _ queries: [String]) -> ParallelReplies {
        let replies = ParallelReplies()
        for query in queries {
            replies.group.enter()
            Thread.detachNewThread {
                let reply = try? index.searchContext(query: query, speaker: nil, kind: .all, dateFrom: nil, dateTo: nil, maxItems: 10, mode: .hybrid)
                replies.set(query, reply)
                replies.group.leave()
            }
        }
        return replies
    }

    func testFourSearchesAtOnceAllUseMeaning() async throws {
        try writeLibrary()
        let index = try makeMeaningIndex(settings: patientSettings())
        await indexMeaning(index)
        let meaning = try XCTUnwrap(index.meaning)

        embedder.hangQueries(.thenAnswer)
        let queries = ["pricing pushback", "flight", "tomato seedlings", "cheaper tier"]
        let replies = searchAtOnce(index, queries)
        await eventually { [embedder] in embedder!.activeQueries == 1 && meaning.queriesWaiting == 3 }
        XCTAssertEqual(meaning.queriesWaiting, 3, "the other three wait for the one with the embedder")
        embedder.releaseHang()
        await replies.wait()

        for query in queries {
            let reply = try XCTUnwrap(replies[query], query)
            XCTAssertEqual(reply.modeUsed, "hybrid", query)
            XCTAssertTrue(reply.semanticReady, query)
            XCTAssertFalse(reply.note?.contains("did not answer") == true, reply.note ?? "")
            XCTAssertFalse(reply.note?.contains("paused") == true, reply.note ?? "")
        }
        XCTAssertEqual(Set(embedder.queries), Set(queries), "each search sent its own query")
        XCTAssertEqual(try status(index).semanticSearch, "ready", "waiting is not a failure")
    }

    func testSearchesBeyondTheWaitingLimitAreWordSearchesThatDoNotPauseMeaning() async throws {
        try writeLibrary()
        let index = try makeMeaningIndex(settings: patientSettings(maxWaiting: 1))
        await indexMeaning(index)
        let meaning = try XCTUnwrap(index.meaning)

        embedder.hangQueries(.thenAnswer)
        let held = searchAtOnce(index, ["pricing pushback", "flight"])
        await eventually { [embedder] in embedder!.activeQueries == 1 && meaning.queriesWaiting == 1 }
        XCTAssertEqual(meaning.queriesWaiting, 1)

        let overflow = try hybrid(index, "tomato seedlings")
        XCTAssertEqual(overflow.modeUsed, "lexical")
        XCTAssertTrue(overflow.note?.contains("busy") == true, overflow.note ?? "no note")
        XCTAssertFalse(overflow.note?.contains("did not answer") == true, overflow.note ?? "")
        XCTAssertFalse(overflow.note?.contains("paused") == true, overflow.note ?? "")
        XCTAssertEqual(try status(index).semanticSearch, "ready", "a full queue is not a failure")

        embedder.releaseHang()
        await held.wait()
        XCTAssertEqual(held["pricing pushback"]?.modeUsed, "hybrid")
        XCTAssertEqual(held["flight"]?.modeUsed, "hybrid")
        XCTAssertEqual(try hybrid(index, "tomato seedlings").modeUsed, "hybrid", "no pause followed")
    }

    func testAFailedQueryStillPausesAndTheSearchesWaitingBehindItDoNotAskAgain() async throws {
        try writeLibrary()
        let clock = TestClock()
        let index = try makeMeaningIndex(settings: patientSettings(), clock: clock)
        await indexMeaning(index)
        let meaning = try XCTUnwrap(index.meaning)

        embedder.setFailQueries(true)
        embedder.hangQueries(.thenAnswer)
        let queries = ["pricing pushback", "flight", "tomato seedlings"]
        let replies = searchAtOnce(index, queries)
        await eventually { [embedder] in embedder!.activeQueries == 1 && meaning.queriesWaiting == 2 }
        embedder.releaseHang()
        await replies.wait()

        for query in queries {
            XCTAssertEqual(replies[query]?.modeUsed, "lexical", query)
        }
        XCTAssertEqual(embedder.queries.count, 1, "the waiting searches saw the pause and did not ask")
        let paused = try status(index)
        XCTAssertEqual(paused.semanticSearch, "unavailable")
        XCTAssertTrue(paused.semanticSearchDetail?.contains("paused") == true, paused.semanticSearchDetail ?? "")

        embedder.setFailQueries(false)
        clock.advance(31)
        XCTAssertEqual(try hybrid(index, "flight").modeUsed, "hybrid")
    }
}

/// Replies written from background threads, read after `wait()`.
private final class ParallelReplies: @unchecked Sendable {
    let group = DispatchGroup()
    private let lock = NSLock()
    private var replies: [String: ContextSearchResult] = [:]

    func set(_ query: String, _ reply: ContextSearchResult?) {
        lock.withLock { replies[query] = reply }
    }

    subscript(query: String) -> ContextSearchResult? { lock.withLock { replies[query] } }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            group.notify(queue: .global()) { continuation.resume() }
        }
    }
}
