import XCTest
@testable import transcripted_mcp

/// Promise: each meaning threshold holds where the real model's similarities
/// live (0.6 to 0.9). A capture found only by meaning is shown and counted
/// from 0.70; with no query word anywhere in scope it needs 0.80; `strong`
/// by meaning needs 0.78, a 0.03 lead, the top passage holding enough of the
/// query, and no query word missing from every capture; under 0.70 with few
/// query words the reply says the evidence is thin; and
/// `total_items_matched` counts only word matches and plausible meaning
/// matches.
final class MeaningThresholdTests: MeaningFixtureCase {
    /// Dictation entries, each pinned to `similarity` with every query (the
    /// query side is fixed, so only the passage side varies). Texts are long
    /// enough to take no short-passage penalty.
    private func pinnedLibrary(_ entries: [(text: String, similarity: Double)]) async throws -> TranscriptIndex {
        embedder.pinQueries()
        var texts: [String] = []
        for (offset, entry) in entries.enumerated() {
            let marker = "pinmark" + String(UnicodeScalar(UInt8(97 + offset)))
            embedder.pin(marker, similarity: entry.similarity)
            let text = "\(entry.text) \(marker)"
            XCTAssertGreaterThanOrEqual(text.count, MeaningPassageRules.shortCharacters, "keep fixture texts unpenalized")
            texts.append(text)
        }
        try writeDictations(texts)
        let index = try makeMeaningIndex()
        await indexMeaning(index)
        XCTAssertEqual(index.meaningState, .ready)
        return index
    }

    private let invoice = "Sent the invoice reminder to the client this morning and logged it in the tracker"
    private let numbers = "Walked through the quarterly numbers with the team and agreed to look again next month"
    private let offsite = "Picked the venue for the spring offsite and asked everyone to hold the second week"
    private let garden = "Moved the planter boxes to the sunny side of the porch before the rain came through"
    private let phone = "Called the bank about the card that stopped working and they are mailing a new one"

    func testAMeaningOnlyMatchIsShownAndCountedFromSeventyHundredths() async throws {
        let index = try await pinnedLibrary([(invoice, 0.30), (numbers, 0.71), (offsite, 0.69)])
        let reply = try hybrid(index, "invoice")
        XCTAssertEqual(identities(reply), [dictationID(1), dictationID(0)])
        XCTAssertEqual(reply.results.first?.match, .meaning)
        XCTAssertEqual(reply.results.first?.similarity, 0.71)
        XCTAssertEqual(reply.totalItemsMatched, 2, "the 0.69 entry is neither shown nor counted")
        XCTAssertFalse(reply.truncated)
    }

    func testWithNoQueryWordInScopeAMeaningMatchNeedsEightyHundredths() async throws {
        let shown = try await pinnedLibrary([(numbers, 0.81), (offsite, 0.79)])
        let reply = try hybrid(shown, "zephyrine")
        XCTAssertEqual(identities(reply), [dictationID(0)])
        XCTAssertEqual(reply.missingTerms, ["zephyrine"])
        XCTAssertEqual(reply.matchQuality, "weak", "never strong with a query word in no capture")
        XCTAssertTrue(reply.note?.contains("No capture in scope contains: zephyrine") == true, reply.note ?? "no note")
    }

    func testBelowEightyHundredthsWithNoQueryWordTheReplyIsNone() async throws {
        let index = try await pinnedLibrary([(numbers, 0.79), (offsite, 0.75)])
        let reply = try hybrid(index, "zephyrine")
        XCTAssertTrue(reply.results.isEmpty)
        XCTAssertEqual(reply.matchQuality, "none")
        XCTAssertEqual(reply.totalItemsMatched, 0)
    }

    // MARK: - strong by meaning (semantic mode, so the word rule cannot decide)

    private func semantic(_ index: TranscriptIndex, _ query: String) throws -> ContextSearchResult {
        try index.searchContext(query: query, speaker: nil, kind: .all, dateFrom: nil, dateTo: nil, mode: .semantic)
    }

    private let budgetReview = "The budget review moved to Thursday because the finance lead was out sick all week"

    func testStrongByMeaningAtSeventyEightWithALeadAndEnoughOfTheQuery() async throws {
        let index = try await pinnedLibrary([(budgetReview, 0.80), (numbers, 0.76)])
        let reply = try semantic(index, "budget review")
        XCTAssertEqual(identities(reply).first, dictationID(0))
        XCTAssertEqual(reply.matchQuality, "strong")
    }

    func testJustUnderSeventyEightIsWeak() async throws {
        let index = try await pinnedLibrary([(budgetReview, 0.77), (numbers, 0.70)])
        XCTAssertEqual(try semantic(index, "budget review").matchQuality, "weak")
    }

    func testALeadUnderThreeHundredthsIsWeak() async throws {
        let index = try await pinnedLibrary([(budgetReview, 0.80), (numbers, 0.785)])
        XCTAssertEqual(try semantic(index, "budget review").matchQuality, "weak")
    }

    func testATopPassageHoldingOneOfSeveralQueryWordsIsWeakHoweverSimilar() async throws {
        // Every query word is in the library, but the top passage holds one.
        let index = try await pinnedLibrary([
            ("The budget conversation went fine and nobody pushed back on the main numbers at all", 0.86),
            ("The quarterly review is on Thursday morning in the big room on the third floor today", 0.20),
        ])
        for reply in [try semantic(index, "budget review thursday"), try hybrid(index, "budget review thursday")] {
            XCTAssertEqual(identities(reply).first, dictationID(0))
            XCTAssertEqual(reply.missingTerms, [])
            XCTAssertEqual(reply.matchQuality, "weak", "one of three words is not enough")
        }
    }

    func testAMissingQueryWordKeepsTheReplyWeakAndTheNote() async throws {
        let index = try await pinnedLibrary([(budgetReview, 0.95), (numbers, 0.60)])
        let reply = try hybrid(index, "Zorblax budget")
        XCTAssertEqual(identities(reply).first, dictationID(0))
        XCTAssertEqual(reply.missingTerms, ["zorblax"])
        XCTAssertEqual(reply.matchQuality, "weak")
        XCTAssertTrue(reply.note?.contains("No capture in scope contains: zorblax") == true, reply.note ?? "no note")
    }

    // MARK: - thin evidence

    func testUnderSeventyHundredthsWithOneQueryWordTheReplySaysTheEvidenceIsThin() async throws {
        let index = try await pinnedLibrary([(budgetReview, 0.69), ("Started the forecast sheet for next year and shared it with the whole team", 0.10)])
        let reply = try hybrid(index, "budget forecast")
        XCTAssertEqual(identities(reply).first, dictationID(0))
        XCTAssertEqual(reply.matchQuality, "weak")
        XCTAssertTrue(reply.note?.contains("Thin evidence") == true, reply.note ?? "no note")
    }

    func testAtSeventyTwoTheNoteDoesNotCallItThin() async throws {
        let index = try await pinnedLibrary([(budgetReview, 0.72), ("Started the forecast sheet for next year and shared it with the whole team", 0.10)])
        let reply = try hybrid(index, "budget forecast")
        XCTAssertEqual(reply.matchQuality, "weak")
        XCTAssertFalse(reply.note?.contains("Thin evidence") == true, reply.note ?? "no note")
    }

    // MARK: - counts

    func testTotalItemsMatchedCountsWordMatchesAndPlausibleMeaningMatchesOnly() async throws {
        let index = try await pinnedLibrary([(invoice, 0.20), (numbers, 0.75), (offsite, 0.72), (garden, 0.65), (phone, 0.62)])
        let all = try hybrid(index, "invoice")
        XCTAssertEqual(all.totalItemsMatched, 3, "one word match and two meaning matches at 0.70 or above")
        XCTAssertEqual(Set(identities(all)), [dictationID(0), dictationID(1), dictationID(2)])
        XCTAssertFalse(all.truncated)

        let cut = try hybrid(index, "invoice", maxItems: 2)
        XCTAssertEqual(cut.results.count, 2)
        XCTAssertEqual(cut.totalItemsMatched, 3)
        XCTAssertTrue(cut.truncated)
    }
}
