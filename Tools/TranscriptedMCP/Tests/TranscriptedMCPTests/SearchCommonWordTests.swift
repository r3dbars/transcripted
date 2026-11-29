import XCTest
@testable import transcripted_mcp

/// Promise: words that carry no topic never make a match on their own. That
/// covers the English filler list and, in any language, a word found in a
/// large share of the library. Words that are also names, acronyms or topics
/// stay searchable.
final class SearchCommonWordTests: WordSearchFixtureCase {
    /// Sixty notes that all share their function words, plus one about the budget.
    private func writeSpanishLibrary() throws {
        var notes = (0..<60).map { "Notas de la reunión con el equipo número \($0)" }
        notes.append("El presupuesto de la campaña sube en marzo")
        try writeDictations(notes)
    }

    func testAWordInMostOfTheLibraryCannotMatchOnItsOwnInAnyLanguage() throws {
        try writeSpanishLibrary()
        let index = try makeIndex()

        let result = try search(index, "¿Qué dijimos sobre el presupuesto?")
        XCTAssertEqual(identities(result), [dictationID(60)], "notes sharing only \"el\" are not matches")
        XCTAssertEqual(result.totalItemsMatched, 1)
        XCTAssertNotEqual(result.matchQuality, "strong")
        XCTAssertTrue(Set(result.missingTerms).isSuperset(of: ["dijimos", "sobre"]), "\(result.missingTerms)")
    }

    func testAQueryOfOnlyCommonWordsNeedsEveryOneAndIsNeverStrong() throws {
        try writeSpanishLibrary()
        try writeDictations(["Notas sueltas del viaje"], date: "2026-04-08")
        let index = try makeIndex()

        let result = try search(index, "notas reunión")
        XCTAssertEqual(result.totalItemsMatched, 60, "every note holding both words, and only those")
        XCTAssertFalse(identities(result).contains(dictationID(0, date: "2026-04-08")))
        XCTAssertEqual(result.matchQuality, "weak")
        XCTAssertTrue(result.note?.contains("every word was required") == true, result.note ?? "no note")
    }

    func testASmallLibraryNeverCallsAWordCommon() throws {
        try writeDictations([
            "ferry tickets for Saturday",
            "the ferry was late",
            "ferry schedule changed again",
            "Dana took the ferry",
            "ferry photos from Marcus",
        ])
        let index = try makeIndex()

        let result = try search(index, "ferry")
        XCTAssertEqual(result.totalItemsMatched, 5, "a word in every capture of a tiny library still matches")
        XCTAssertEqual(result.matchQuality, "strong")
    }

    func testFillerOnlyQueriesAreNeverStrong() throws {
        try writeDictations([
            "you know the deal, it's the usual",
            "the plan is fine, you know",
            "it's raining again",
        ])
        let index = try makeIndex()

        for query in ["the", "you know", "it's", "what did we say"] {
            let result = try search(index, query)
            XCTAssertNotEqual(result.matchQuality, "strong", query)
        }
        XCTAssertEqual(try search(index, "you know").totalItemsMatched, 2, "filler needs every one of its words")
    }

    func testCapitalsKeepNamesAndAcronymsThatLookLikeFiller() {
        XCTAssertEqual(SearchQuery("what did Will say about the launch").terms.map(\.word), ["will", "launch"])
        XCTAssertEqual(SearchQuery("what will we decide about the launch").terms.map(\.word), ["decide", "launch"])
        XCTAssertEqual(SearchQuery("US pricing for the IT budget").terms.map(\.word), ["us", "pricing", "it", "budget"])
        XCTAssertEqual(SearchQuery("Thanks. Will you send the deck?").terms.map(\.word), ["thanks", "send", "deck"])
        XCTAssertEqual(SearchQuery("what did I say on Nov 9 about the deck").terms.map(\.word), ["deck"])
    }

    func testCapitalsSayNothingInAnAllCapsOrTitleCaseQuery() {
        XCTAssertEqual(SearchQuery("WHAT DID WE DECIDE ABOUT PRICING").terms.map(\.word), ["decide", "pricing"])
        XCTAssertEqual(SearchQuery("What Did We Decide About Pricing").terms.map(\.word), ["decide", "pricing"])
    }

    func testWordsThatAreAlsoTopicsAreSearched() {
        XCTAssertEqual(SearchQuery("next steps for the June launch").terms.map(\.word), ["next", "steps", "june", "launch"])
    }

    func testOneNonLatinCharacterIsAWord() {
        let query = SearchQuery("会")
        XCTAssertEqual(query.terms.map(\.word), ["会"])
        XCTAssertFalse(query.requiresEveryTerm)
    }

    func testANameThatLooksLikeFillerFindsTheCaptureAboutThatPerson() throws {
        // The note about Will is the older one, so recency cannot lift it.
        try writeDictations([
            "Will owns the launch checklist now",
            "the checklist is done",
        ])
        let index = try makeIndex()

        let result = try search(index, "what did Will say about the checklist")
        XCTAssertEqual(identities(result), [dictationID(0), dictationID(1)])
        XCTAssertEqual(result.queryTerms, ["will", "checklist"])
        XCTAssertEqual(result.matchQuality, "strong")
    }
}
