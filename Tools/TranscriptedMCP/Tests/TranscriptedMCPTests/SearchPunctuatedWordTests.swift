import XCTest
@testable import transcripted_mcp

/// Promise: a word with punctuation between its letters or digits
/// ("o'clock", "follow-up", "1.1.78", "dana@example.com") is searched as one
/// word. It finds captures that wrote it with the punctuation, split at it, or
/// joined; it never matches on a stray piece of itself.
final class SearchPunctuatedWordTests: WordSearchFixtureCase {
    func testAnApostropheWordFindsTheCaptureThatSaysIt() throws {
        try writeDictations([
            "Meet at nine o'clock by the dock",
            "The clock tower is old",
            "Marcus said O to everyone",
        ])
        let index = try makeIndex()

        let result = try search(index, "o'clock")
        XCTAssertEqual(identities(result), [dictationID(0)])
        XCTAssertEqual(result.queryTerms, ["o'clock"])
        XCTAssertEqual(result.missingTerms, [])
    }

    func testANameWithAnApostropheFindsThatName() throws {
        try writeDictations([
            "Dana O'Brien sent the invoice",
            "Brien Lake trail is closed",
        ])
        let index = try makeIndex()

        let result = try search(index, "what did O'Brien say")
        XCTAssertEqual(identities(result), [dictationID(0)])
        XCTAssertEqual(result.queryTerms, ["o'brien"])
    }

    func testAVersionStringIsOneWordAndAnAbsentVersionMatchesNothing() throws {
        try writeDictations([
            "Shipped version 1.1.77 to the testers",
            "Ordered 1 crate and 78 jars",
            "Bumped the build to 1.1.6",
        ])
        let index = try makeIndex()

        let absent = try search(index, "1.1.78")
        XCTAssertTrue(absent.results.isEmpty, "a stray 1 or 78 is not the version: \(identities(absent))")
        XCTAssertEqual(absent.matchQuality, "none")
        XCTAssertEqual(absent.missingTerms, ["1.1.78"])

        let present = try search(index, "1.1.77")
        XCTAssertEqual(identities(present), [dictationID(0)])
        XCTAssertEqual(present.matchQuality, "strong")
    }

    func testAHyphenatedWordFindsBothSpellingsButNotHalfOfIt() throws {
        try writeDictations([
            "Send the follow-up email to Priya",
            "Followup notes are in the shared doc",
            "Follow the river down to the bridge",
        ])
        let index = try makeIndex()

        let result = try search(index, "follow-up")
        XCTAssertEqual(Set(identities(result)), [dictationID(0), dictationID(1)])
        XCTAssertEqual(result.queryTerms, ["follow-up"])
    }

    func testAHyphenatedQueryWordFindsTheWordWrittenJoined() throws {
        try writeDictations(["Email the landlord about the leak", "Mail arrived late"])
        let index = try makeIndex()

        XCTAssertEqual(identities(try search(index, "e-mail")), [dictationID(0)])
    }

    func testAnEmailAddressIsOneWord() throws {
        try writeDictations([
            "Write to dana@example.com about the lease",
            "An example of a good lease",
        ])
        let index = try makeIndex()

        let result = try search(index, "dana@example.com")
        XCTAssertEqual(identities(result), [dictationID(0)])
        XCTAssertEqual(result.queryTerms, ["dana@example.com"])
    }

    func testAnElidedArticleFindsTheWordWithOrWithoutIt() throws {
        try writeDictations([
            "Réunion avec l'équipe demain matin",
            "Nouvelle équipe de nuit",
            "Le jardin est fermé",
        ])
        let index = try makeIndex()

        let result = try search(index, "l'équipe")
        XCTAssertEqual(Set(identities(result)), [dictationID(0), dictationID(1)])
        XCTAssertEqual(result.queryTerms, ["l'équipe"])
    }

    func testPunctuatedWordsAreReportedAsTypedInLowercase() {
        let query = SearchQuery("Follow-Up on GPT-4 at 10:30 with Dana's team")
        XCTAssertEqual(query.terms.map(\.word), ["follow-up", "gpt-4", "10:30", "dana", "team"])
    }

    func testAContractionIsCheckedAsAWholeWord() {
        XCTAssertEqual(SearchQuery("why can't we ship the kiln").terms.map(\.word), ["ship", "kiln"])
        XCTAssertTrue(SearchQuery("y'all can't").requiresEveryTerm, "contractions alone are filler")
        XCTAssertEqual(SearchQuery("we'd better ask about the wed rehearsal").terms.map(\.word), ["better", "ask", "wed", "rehearsal"])
    }
}
