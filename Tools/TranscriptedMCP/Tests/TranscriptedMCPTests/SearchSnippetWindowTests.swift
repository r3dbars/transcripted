import XCTest
@testable import transcripted_mcp

/// Promise: a `search` snippet is never longer than the cap. A longer line or
/// entry is cut to the stretch that holds the query's words, at word
/// boundaries, and says it was cut. Short text is returned untouched.
final class SearchSnippetWindowTests: XCTestCase {
    private let filler = String(repeating: "We talked about the weather and the weekend plans for a while. ", count: 12)

    func testShortTextIsReturnedUntouched() {
        let text = "Priya wants the annual plan pricing settled by Friday."
        let cut = SearchSnippetWindow.window(text, words: ["pricing"])
        XCTAssertEqual(cut.text, text)
        XCTAssertFalse(cut.truncated)
    }

    func testALongEntryIsCutToTheWordsThatMatched() {
        let text = filler + "Then Marcus said the pricing tiers should launch in January. " + filler
        let cut = SearchSnippetWindow.window(text, words: ["pricing", "january"])

        XCTAssertTrue(cut.truncated)
        XCTAssertTrue(cut.text.contains("pricing tiers should launch in January"), cut.text)
        XCTAssertLessThanOrEqual(cut.text.count, SearchSnippetWindow.maxCharacters + 2, "the cap plus one mark at each end")
        XCTAssertTrue(cut.text.hasPrefix("…"))
        XCTAssertTrue(cut.text.hasSuffix("…"))
    }

    func testTheWindowPrefersTheStretchWithMoreOfTheQuery() {
        // "pricing" alone appears early; "pricing" and "refund" together appear late.
        let text = "Quick pricing aside. " + filler + filler + "Dana confirmed the refund policy and the pricing change together. " + filler
        let cut = SearchSnippetWindow.window(text, words: ["pricing", "refund"])
        XCTAssertTrue(cut.text.contains("refund policy and the pricing change"), cut.text)
    }

    func testAStemmedFormStillAnchorsTheWindow() {
        let text = filler + filler + "Nobody liked the new prices on the plan page. " + filler
        let cut = SearchSnippetWindow.window(text, words: ["pricing"])
        XCTAssertTrue(cut.text.contains("new prices on the plan page"), cut.text)
    }

    func testTextWithNoQueryWordKeepsItsBeginning() {
        let text = "Opening line that sets the scene. " + filler + filler
        let cut = SearchSnippetWindow.window(text, words: ["kubernetes"])
        XCTAssertTrue(cut.truncated)
        XCTAssertTrue(cut.text.hasPrefix("Opening line that sets the scene."), cut.text)
        XCTAssertTrue(cut.text.hasSuffix("…"))
    }

    func testCutsLandOnWordBoundaries() {
        let text = filler + "The pricing decision was final. " + filler
        let cut = SearchSnippetWindow.window(text, words: ["pricing"])
        let body = cut.text.trimmingCharacters(in: CharacterSet(charactersIn: "…"))
        let known = Set(text.split(separator: " ").map(String.init))
        for word in body.split(separator: " ") {
            XCTAssertTrue(known.contains(String(word)), "cut left a partial word: \(word)")
        }
    }

    func testAMatchAtTheVeryEndKeepsTheEnd() {
        let text = filler + filler + "Last thing: ship the pricing page."
        let cut = SearchSnippetWindow.window(text, words: ["pricing"])
        XCTAssertTrue(cut.text.hasSuffix("ship the pricing page."), cut.text)
        XCTAssertTrue(cut.text.hasPrefix("…"))
    }

    func testAReplyMarksOnlyTheSnippetsItCut() {
        let long = filler + "The pricing tiers were approved. " + filler
        var reply = ContextSearchResult(
            results: [
                ContextSearchGroup(
                    kind: .dictation, title: "Note", filename: "Dictations_2026-11-27", entryId: "dictation-1",
                    date: "2026-11-27", datetime: "2026-11-27T09:15:00-06:00",
                    snippets: [
                        ContextSearchSnippet(text: long, speaker: nil, speakerId: nil, timestamp: nil, sourceAppName: "Notes", delivery: "pasted"),
                        ContextSearchSnippet(text: "Short pricing note.", speaker: nil, speakerId: nil, timestamp: nil, sourceAppName: "Notes", delivery: "pasted"),
                    ]
                ),
            ],
            totalItemsMatched: 1,
            truncated: false
        )
        SearchSnippetWindow.apply(to: &reply, words: ["pricing"])

        let snippets = reply.results[0].snippets
        XCTAssertEqual(snippets[0].truncated, true)
        XCTAssertTrue(snippets[0].text.contains("pricing tiers were approved"))
        XCTAssertNil(snippets[1].truncated)
        XCTAssertEqual(snippets[1].text, "Short pricing note.")
    }
}
