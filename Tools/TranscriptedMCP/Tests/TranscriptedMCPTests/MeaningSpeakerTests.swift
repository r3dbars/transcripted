import XCTest
@testable import transcripted_mcp

/// Promise: with a speaker filter, a meeting is ranked by meaning only on
/// that person's own words, never on what others said to them. Meaning
/// reads only windows that are nearly all their words (a short "go ahead"
/// from someone else is fine); their other turns are found by words, and
/// snippets show only their turns.
final class MeaningSpeakerTests: MeaningFixtureCase {
    private let meeting = "Call_2026-05-04_10-00-00"
    private let pricingMonologue = """
        Honestly the client balked at the cost of the annual plan and said the pricing for seats is too expensive \
        for them to afford this year, so the budget conversation is going to come back the next time we talk to them, \
        and I think we should be ready with a cheaper tier and a clear answer on what each seat costs before then, \
        because the complaint was loud and it came from the person who signs off on spend
        """

    func testOthersWordsAreNeverCreditedToTheSpeaker() async throws {
        try writeTurns(meeting, [
            (user: true, text: "Okay sure, go ahead"),
            (user: false, text: pricingMonologue),
        ])
        let index = try makeMeaningIndex()
        await indexMeaning(index)

        let unfiltered = try hybrid(index, "pushback on what we charge")
        XCTAssertTrue(identities(unfiltered).contains(meeting), "the meeting is about pricing")

        let you = try hybrid(index, "pushback on what we charge", speaker: "You")
        XCTAssertFalse(identities(you).contains(meeting), "the pricing words were Priya's, not the user's")
        XCTAssertTrue(you.results.isEmpty)
        XCTAssertTrue(try search(index, "pushback on what we charge", speaker: "You").results.isEmpty)

        let priya = try hybrid(index, "pushback on what we charge", speaker: "Priya")
        XCTAssertEqual(identities(priya), [meeting], "Priya said it; the window is nearly all hers")
        XCTAssertEqual(priya.results.first?.match, .meaning)
        XCTAssertEqual(Set(priya.results.flatMap { $0.snippets.compactMap(\.speaker) }), ["Priya Raman"])
    }

    func testAWindowMixingSpeakersIsLeftToWordMatching() async throws {
        // Both talk in one window: the user about money, Priya about travel.
        try writeTurns(meeting, [
            (user: true, text: "The client balked at the cost of the plan"),
            (user: false, text: "My flight lands late so I will miss the first session"),
        ])
        let index = try makeMeaningIndex()
        await indexMeaning(index)

        let priya = try hybrid(index, "pushback on what we charge", speaker: "Priya")
        XCTAssertTrue(priya.results.isEmpty, "the window's vector holds the user's words too")
        XCTAssertEqual(priya.modeUsed, "lexical", "no window of Priya's own words is in scope")

        // Her own words still match by words.
        let flight = try hybrid(index, "flight", speaker: "Priya")
        XCTAssertEqual(identities(flight), [meeting])
        XCTAssertEqual(Set(flight.results.flatMap { $0.snippets.compactMap(\.speaker) }), ["Priya Raman"])

        let semantic = try index.searchContext(
            query: "pushback on what we charge", speaker: "Priya", kind: .meeting, dateFrom: nil, dateTo: nil, mode: .semantic
        )
        XCTAssertEqual(semantic.modeUsed, "lexical")
        XCTAssertTrue(semantic.note?.contains("speaker filter") == true, semantic.note ?? "no note")
    }

    func testTheUsersOwnMonologueIsFoundByMeaning() async throws {
        try writeTurns(meeting, [
            (user: true, text: pricingMonologue),
            (user: false, text: "Okay, makes sense, let us pick it up next week then"),
        ])
        let index = try makeMeaningIndex()
        await indexMeaning(index)

        let you = try hybrid(index, "pushback on what we charge", speaker: "You")
        XCTAssertEqual(you.modeUsed, "hybrid")
        XCTAssertEqual(identities(you), [meeting])
        XCTAssertEqual(you.results.first?.match, .meaning)
        XCTAssertEqual(Set(you.results.flatMap { $0.snippets.compactMap(\.speaker) }), ["You"])
    }
}
