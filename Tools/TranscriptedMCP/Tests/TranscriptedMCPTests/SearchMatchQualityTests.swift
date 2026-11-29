import XCTest
@testable import transcripted_mcp

/// Promise: a search matches any of the query's content words, ranks items
/// holding more and rarer words higher, and says honestly how good the best
/// match is. One misspelled or absent word never hides the rest; `strong`
/// means the best passage holds the query together; a question the library
/// cannot answer is never `strong`.
final class SearchMatchQualityTests: WordSearchFixtureCase {
    func testARealWordWithAMisspelledOneStillFindsTheRealWord() throws {
        try writeDictations([
            "The airpods kept dropping on calls",
            "Bought new headphones for the gym",
        ])
        let index = try makeIndex()

        let result = try search(index, "airpods garbel")
        XCTAssertEqual(identities(result), [dictationID(0)])
        XCTAssertEqual(result.missingTerms, ["garbel"])
        XCTAssertEqual(result.matchQuality, "weak")
        XCTAssertTrue(result.note?.contains("garbel") == true, result.note ?? "no note")
    }

    func testAWordFoundNowhereIsLeftOutOfTheScore() throws {
        try writeDictations(["The airpods kept dropping on calls"])
        let index = try makeIndex()

        let withTypo = try search(index, "airpods garbel")
        let alone = try search(index, "airpods")
        XCTAssertEqual(withTypo.results.first?.score, alone.results.first?.score)
        XCTAssertEqual(alone.matchQuality, "strong")
    }

    func testTwoWordsNeverSaidTogetherReturnBothSidesAsAWeakMatch() throws {
        try writeDictations([
            "Weather looks sunny for the picnic",
            "Pricing page needs new copy",
            "Marcus fixed the gate",
        ])
        try writeMeeting("Call_2026-04-09_10-00-00", date: "2026-04-09T10:00:00-0500", utterances: [
            ("system_0", 0, 5, "The weather turned cold by noon"),
        ])
        let index = try makeIndex()

        let result = try search(index, "weather pricing")
        XCTAssertEqual(Set(identities(result)), [dictationID(0), dictationID(1), "Call_2026-04-09_10-00-00"])
        for item in result.results {
            XCTAssertEqual(item.matchedTerms?.count, 1, "no capture holds both words")
        }
        XCTAssertEqual(result.matchQuality, "weak")
        XCTAssertEqual(result.missingTerms, [])
        let note = try XCTUnwrap(result.note)
        XCTAssertTrue(note.contains("No single passage holds every query word"), note)
        XCTAssertTrue(note.contains("lacks: "), note)
    }

    func testACaptureHoldingMoreOfTheWordsRanksFirst() throws {
        try writeDictations([
            "the ferry was late again",
            "lighthouse ferry tickets went on sale",
            "lighthouse lamp was replaced",
        ])
        let index = try makeIndex()

        let result = try search(index, "lighthouse ferry")
        XCTAssertEqual(identities(result).first, dictationID(1))
        XCTAssertEqual(result.totalItemsMatched, 3, "one shared word is still a match")
        XCTAssertEqual(result.matchQuality, "strong")
    }

    func testAQuestionTheLibraryCannotAnswerIsNeverStrong() throws {
        try writeDictations([
            "Car appointment moved to Friday",
            "Priya confirmed the warehouse lease",
        ])
        let index = try makeIndex()

        let result = try search(index, "when is my next dentist appointment")
        XCTAssertNotEqual(result.matchQuality, "strong")
        XCTAssertTrue(result.missingTerms.contains("dentist"))
        XCTAssertTrue(result.note?.contains("dentist") == true, result.note ?? "no note")
    }

    func testAOneWordQueryThatIsFoundIsStrong() throws {
        try writeDictations(["lighthouse lamp was replaced", "Dana baked bread"])
        let index = try makeIndex()

        XCTAssertEqual(try search(index, "lighthouse").matchQuality, "strong")
    }

    func testGibberishMatchesNothingEvenNextToFiller() throws {
        try writeDictations(["Dana baked bread", "what did we say to the landlord"])
        let index = try makeIndex()

        let result = try search(index, "what did we say about zorvex")
        XCTAssertTrue(result.results.isEmpty)
        XCTAssertEqual(result.matchQuality, "none")
        XCTAssertEqual(result.missingTerms, ["zorvex"])
    }
}
