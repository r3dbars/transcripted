import MCP
import XCTest
@testable import transcripted_mcp

/// Promise: with vectors, the default search ranks captures by meaning plus a
/// small bonus for the query's words, in one list across kinds, under the
/// same kind, date and speaker filters as word search; a word match is never
/// lost while indexing is partial; `semantic` is similarity alone; and
/// `match_quality` tells a clear match from thin evidence and from nothing.
final class MeaningRankingTests: MeaningFixtureCase {
    private let pricingMeeting = "Call_2026-05-04_10-00-00"
    private let travelMeeting = "Call_2026-05-06_10-00-00"

    private func writeLibrary() throws {
        try writeTalk(pricingMeeting, date: "2026-05-04T10:00:00-0500", [
            "Honestly the client balked at the cost of the annual plan",
            "Then we should look at a cheaper tier before they walk",
        ])
        try writeTalk(travelMeeting, date: "2026-05-06T10:00:00-0500", [
            "My flight lands late so I will miss the first session",
            "Grab a later boarding slot, the itinerary has room",
        ])
        try writeDictations([
            "Remember the budget conversation with the finance lead",
            "Water the tomato seedlings before the greenhouse closes",
        ])
        try writeFixture(
            makeWritingDayMarkdown(date: "2026-05-05", entries: [(
                "writing-20260505-094211-387-4f2a9c1e", "2026-05-05T14:42:11.387Z",
                "9:42 AM - Recruiter follow-up", "Mail", "com.apple.mail",
                9, 60, 0, "Ask the recruiter when the candidate can do a second interview"
            )]),
            filename: "Writing_2026-05-05",
            to: captureDir
        )
    }

    private func indexed() async throws -> TranscriptIndex {
        try writeLibrary()
        let index = try makeMeaningIndex()
        await indexMeaning(index)
        return index
    }

    func testAParaphraseWithNoSharedWordIsFoundByMeaning() async throws {
        let index = try await indexed()
        XCTAssertFalse(identities(try search(index, "pushback on what we charge", mode: .lexical)).contains(pricingMeeting))

        let reply = try hybrid(index, "pushback on what we charge")
        XCTAssertEqual(reply.modeUsed, "hybrid")
        XCTAssertTrue(reply.semanticReady)
        let meeting = try XCTUnwrap(reply.results.first { $0.filename == pricingMeeting })
        XCTAssertEqual(meeting.match, .meaning)
        XCTAssertGreaterThan(meeting.similarity ?? 0, 0.9)
        XCTAssertEqual(meeting.snippets.map(\.speaker), ["You", "Priya Raman"], "the window's turns, in order")
        XCTAssertFalse(identities(reply).contains(travelMeeting), "an unrelated meeting is not shown")
    }

    func testOneListAcrossKindsWithQueryWordsBreakingCloseMeanings() async throws {
        let index = try await indexed()
        // Both the pricing meeting and the budget dictation are about money;
        // only the dictation holds the word "budget".
        let reply = try hybrid(index, "budget")
        XCTAssertEqual(reply.results.prefix(2).map(\.kind), [.dictation, .meeting])
        XCTAssertEqual(reply.results.first?.matchedTerms, ["budget"])
        XCTAssertEqual(reply.results.first?.match, .words)
        XCTAssertEqual(reply.results.dropFirst().first?.match, .meaning)
        // Unrelated captures are not shown at all.
        XCTAssertFalse(identities(reply).contains(travelMeeting))
        XCTAssertEqual(reply.totalItemsMatched, reply.results.count)
    }

    func testKindDateAndSpeakerFiltersApplyToMeaningMatches() async throws {
        let index = try await indexed()
        let meetingsOnly = try hybrid(index, "pushback on what we charge", kind: .meeting)
        XCTAssertTrue(meetingsOnly.results.allSatisfy { $0.kind == .meeting })
        XCTAssertEqual(meetingsOnly.modeUsed, "hybrid")

        let writingOnly = try hybrid(index, "hiring someone new", kind: .writing)
        XCTAssertEqual(writingOnly.results.map(\.kind), [.writing], "writing has a meaning index too")

        let laterDays = try hybrid(index, "pushback on what we charge", dateFrom: "2026-05-05")
        XCTAssertFalse(identities(laterDays).contains(pricingMeeting))

        let priya = try hybrid(index, "pushback on what we charge", speaker: "Priya")
        XCTAssertEqual(priya.results.map(\.filename), [pricingMeeting])
        let speakers = Set(priya.results.flatMap { $0.snippets.compactMap(\.speaker) })
        XCTAssertEqual(speakers, ["Priya Raman"], "a speaker filter keeps only that person's turns")
        let nobody = try hybrid(index, "pushback on what we charge", speaker: "Dana")
        XCTAssertTrue(nobody.results.isEmpty)
    }

    func testWhileIndexingIsPartialWordMatchesKeepTheirPlace() async throws {
        try writeLibrary()
        var settings = MeaningSearch.Settings()
        settings.batchSize = 1
        embedder.failDocuments(afterCalls: 1)
        let index = try makeMeaningIndex(settings: settings)
        let partial = await indexMeaning(index)
        XCTAssertEqual(partial, .failed)
        XCTAssertEqual(index.meaning?.snapshot()?.vectorCount, 1, "newest first: only the travel meeting has a vector")

        let reply = try hybrid(index, "tomato flight")
        XCTAssertEqual(reply.modeUsed, "hybrid")
        let travel = try XCTUnwrap(reply.results.first { $0.filename == travelMeeting })
        XCTAssertNotNil(travel.similarity)
        let dictation = try XCTUnwrap(reply.results.first { $0.kind == .dictation }, "the word match without a vector is still there")
        XCTAssertNil(dictation.similarity)
        XCTAssertEqual(dictation.match, .words)
        XCTAssertEqual(dictation.matchedTerms, ["tomato"])

        // Another helper, with no failure of its own, reports the progress.
        var fast = MeaningSearch.Settings()
        fast.lockRetryDelay = 0.01
        let other = try makeMeaningIndex(embedder: ConceptEmbedder(), settings: fast)
        XCTAssertEqual(other.meaningState, .indexing(done: 1, total: 5))
        // Hold the lock so the reply is read before that helper catches up.
        let lock = try XCTUnwrap(EmbedLockHolder(indexDir: indexDir))
        let progress = try hybrid(other, "tomato flight")
        XCTAssertEqual(progress.semanticProgress, "1/5")
        XCTAssertEqual(progress.modeUsed, "hybrid")
        lock.release()
        await other.meaning?.waitUntilIdle()
        XCTAssertEqual(other.meaningState, .ready)
        XCTAssertNil(try hybrid(other, "tomato flight").semanticProgress)
    }

    func testSemanticModeIsSimilarityAlone() async throws {
        let index = try await indexed()
        let reply = try index.searchContext(query: "budget", speaker: nil, kind: .all, dateFrom: nil, dateTo: nil, mode: .semantic)
        XCTAssertEqual(reply.modeUsed, "semantic")
        XCTAssertFalse(reply.results.isEmpty)
        for item in reply.results {
            XCTAssertEqual(item.match, .meaning)
            XCTAssertEqual(item.score, item.similarity, "no word bonus in semantic mode")
        }
    }

    func testMatchQualityTellsAClearMatchFromThinEvidenceAndFromNothing() async throws {
        let index = try await indexed()

        let clear = try hybrid(index, "tomato seedlings greenhouse")
        XCTAssertEqual(clear.matchQuality, "strong")
        XCTAssertNil(clear.note)

        // Three topics asked at once, one of them barely present.
        let thin = try hybrid(index, "budget layover interview")
        XCTAssertEqual(thin.matchQuality, "weak")
        XCTAssertFalse(thin.results.isEmpty, "weak results are still returned")
        XCTAssertTrue(thin.note?.contains("Thin evidence") == true, thin.note ?? "no note")

        // No word of the query is in the library and nothing is close.
        let nothing = try hybrid(index, "zorvex quimblat")
        XCTAssertEqual(nothing.matchQuality, "none")
        XCTAssertTrue(nothing.results.isEmpty)
        XCTAssertEqual(nothing.modeUsed, "hybrid")
    }

    func testTheReplyCarriesSimilarityAndKeepsTheWordFields() async throws {
        let index = try await indexed()
        let reply = call(index, "search", ["query": .string("what did we say about the budget")])
        XCTAssertEqual(reply["mode_used"] as? String, "hybrid")
        XCTAssertEqual(reply["semantic_ready"] as? Bool, true)
        XCTAssertNil(reply["semantic_progress"], "no progress once indexing is done")
        XCTAssertEqual(reply["query_terms"] as? [String], ["budget"])
        XCTAssertNotNil(reply["missing_terms"])
        XCTAssertNotNil(reply["total_items_matched"])
        XCTAssertNotNil(reply["truncated"])
        let results = try XCTUnwrap(reply["results"] as? [[String: Any]])
        let first = try XCTUnwrap(results.first)
        for key in ["kind", "filename", "title", "date", "datetime", "score", "match", "similarity", "snippets"] {
            XCTAssertNotNil(first[key], "result key \(key)")
        }
    }
}
