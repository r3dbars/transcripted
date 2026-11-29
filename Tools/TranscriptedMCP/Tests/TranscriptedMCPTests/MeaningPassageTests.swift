import XCTest
@testable import transcripted_mcp

/// Promise: captures are cut into the passages that get vectors the same way
/// every time. Meetings become windows of about 80 words of `Speaker: text`
/// lines plus their summary, entries are split at about 160 words, tiny
/// passages get no vector, short ones lose a little similarity, and only a
/// real title reaches the model.
final class MeaningPassageTests: XCTestCase {
    private func words(_ count: Int, _ word: String = "word") -> String {
        Array(repeating: word, count: count).joined(separator: " ")
    }

    private func turn(_ speaker: String, _ start: Double, _ text: String) -> MeaningPassageBuilder.MeetingTurn {
        .init(speaker: speaker, start: start, text: text)
    }

    func testMeetingTurnsBecomeWindowsOfAboutEightyWordsWithSpeakerLines() {
        let turns = (0..<10).map { turn($0 % 2 == 0 ? "You" : "Priya Raman", Double($0 * 10), words(30, "w\($0)")) }
        let passages = MeaningPassageBuilder.meeting(
            filename: "2026-05-04 Meeting at 10 00 AM", date: "2026-05-04", datetime: "2026-05-04T10:00:00",
            title: nil, summary: nil, turns: turns
        )
        // 30-word turns: a window closes once it holds 80 words, so three
        // turns per window, then a last window with the one turn left.
        XCTAssertEqual(passages.map(\.turns.count), [3, 3, 3, 1])
        XCTAssertEqual(passages.map(\.ordinal), [0, 1, 2, 3])
        let first = passages[0]
        XCTAssertEqual(first.text.split(separator: "\n").count, 3)
        XCTAssertTrue(first.text.hasPrefix("You: w0 w0"), first.text)
        XCTAssertTrue(first.text.contains("\nPriya Raman: w1"), first.text)
        XCTAssertEqual(first.turns.map(\.start), [0, 10, 20])
        XCTAssertEqual(Set(passages.map(\.kind)), [.meeting])
        XCTAssertTrue(passages.allSatisfy { $0.entryId == nil && !$0.isSummary })
    }

    func testAMonologueLongerThanTheSplitBecomesSeveralPassages() {
        let passages = MeaningPassageBuilder.meeting(
            filename: "m", date: "2026-05-04", datetime: "2026-05-04T10:00:00",
            title: nil, summary: nil, turns: [turn("You", 0, words(400))]
        )
        XCTAssertEqual(passages.count, 3, "400 words split at 160")
        XCTAssertTrue(passages.allSatisfy { $0.text.hasPrefix("You: ") })
        XCTAssertTrue(passages.allSatisfy { MeaningPassageRules.wordCount($0.text) <= MeaningPassageRules.splitWords + 1 })
    }

    func testTheSummaryIsItsOwnPassageAndCarriesTheRealTitle() {
        let passages = MeaningPassageBuilder.meeting(
            filename: "2026-05-04 Meeting at 10 00 AM", date: "2026-05-04", datetime: "2026-05-04T10:00:00",
            title: "Pricing review with Priya",
            summary: "Priya and the user agreed to hold the spring price and revisit it in June.",
            turns: [turn("Priya Raman", 0, "We hold the spring price and look again in June, agreed?")]
        )
        XCTAssertEqual(passages.count, 2)
        XCTAssertTrue(passages[0].isSummary)
        XCTAssertEqual(passages[0].title, "Pricing review with Priya")
        XCTAssertEqual(passages[0].document, EmbeddingDocument(title: "Pricing review with Priya", text: passages[0].text))
        XCTAssertNil(passages[1].title, "turn windows are embedded without the title")
    }

    func testGenericTitlesNeverReachTheModel() {
        let filename = "2026-05-04 Meeting at 3 21 PM"
        for generic in ["Meeting at 3:21 PM", "Quick notes", "quick note", "  ", "2026-05-04 Meeting at 3 21 PM", "System audio", "Untitled"] {
            XCTAssertTrue(MeaningPassageRules.isGenericTitle(generic, filename: filename), generic)
        }
        XCTAssertTrue(MeaningPassageRules.isGenericTitle(nil, filename: filename))
        XCTAssertFalse(MeaningPassageRules.isGenericTitle("Meeting with Dana about hiring", filename: filename))
        XCTAssertEqual(MeaningPassageRules.realTitle(["Quick notes", "Hiring plan for Q3"], filename: filename), "Hiring plan for Q3")
        XCTAssertNil(MeaningPassageRules.realTitle(["Meeting at 3:21 PM", nil], filename: filename))
    }

    func testEntriesSplitAtAboutOneHundredSixtyWordsAndFragmentsGetNoPassage() {
        let entries: [MeaningPassageBuilder.Entry] = [
            .init(entryId: "e1", title: "Long note", createdAt: "2026-05-04T15:00:00Z", text: words(350), sourceAppName: "Notes", delivery: "pasted"),
            .init(entryId: "e2", title: "ok", createdAt: "2026-05-04T15:01:00Z", text: "ok continue", sourceAppName: "Notes", delivery: "pasted"),
            .init(entryId: "e3", title: "Short", createdAt: "2026-05-04T15:02:00Z", text: "Call the recruiter back about Thursday", sourceAppName: "Mail", delivery: "copied"),
        ]
        let passages = MeaningPassageBuilder.entries(kind: .dictation, filename: "Dictations_2026-05-04", date: "2026-05-04", entries: entries)
        XCTAssertEqual(passages.map(\.entryId), ["e1", "e1", "e1", "e3"], "350 words make three pieces; 'ok continue' is under 30 characters")
        XCTAssertEqual(passages.map { MeaningPassageRules.wordCount($0.text) }, [160, 160, 30, 6])
        XCTAssertTrue(passages.allSatisfy { $0.title == nil }, "entry titles are derived, so none goes in the prompt")
        XCTAssertEqual(passages.last?.label, "Short")
        XCTAssertEqual(passages.last?.sourceAppName, "Mail")
        XCTAssertEqual(passages.last?.delivery, "copied")
        XCTAssertEqual(passages.last?.datetime, "2026-05-04T15:02:00Z")
    }

    func testTextWithoutSpacesIsCutByCharactersAndNothingIsLost() {
        // 3,200 characters of Chinese with no space: one "word".
        let chinese = String(repeating: "我们下周讨论价格问题", count: 320)
        XCTAssertEqual(chinese.count, 3_200)
        let pieces = MeaningPassageRules.split(chinese)
        XCTAssertGreaterThan(pieces.count, 1)
        XCTAssertTrue(pieces.allSatisfy { $0.count <= MeaningPassageRules.splitCharacters / 2 }, "dense characters count double")
        XCTAssertTrue(pieces.allSatisfy { MeaningPassageRules.cost($0) <= MeaningPassageRules.splitCharacters })
        XCTAssertEqual(pieces.joined(), chinese)
    }

    func testALongLinkOrCodeBlobIsCutToo() {
        let link = "https://example.com/" + String(repeating: "a1b2c3d4", count: 250)
        let pieces = MeaningPassageRules.split("See \(link) for the draft")
        XCTAssertGreaterThan(pieces.count, 1)
        XCTAssertTrue(pieces.allSatisfy { MeaningPassageRules.cost($0) <= MeaningPassageRules.splitCharacters })
        XCTAssertEqual(pieces.joined(separator: " ").replacingOccurrences(of: " ", with: ""), "See\(link)forthedraft")
    }

    func testALongSummaryIsSplitAndEveryPieceKeepsTheTitle() {
        let summary = (0..<720).map { "point\($0 % 50)" }.joined(separator: " ")
        let passages = MeaningPassageBuilder.meeting(
            filename: "m", date: "2026-05-04", datetime: "2026-05-04T10:00:00",
            title: "Pricing review", summary: summary, turns: []
        )
        XCTAssertGreaterThan(passages.count, 4)
        XCTAssertTrue(passages.allSatisfy { $0.isSummary && $0.title == "Pricing review" })
        XCTAssertTrue(passages.allSatisfy {
            MeaningPassageRules.wordCount($0.text) <= MeaningPassageRules.splitWords
                && MeaningPassageRules.cost($0.text) <= MeaningPassageRules.splitCharacters
        })
        XCTAssertEqual(passages.map(\.text).joined(separator: " "), summary)
    }

    func testMeetingWindowsStayWithinTheCharacterBudget() {
        let long = (0..<70).map { _ in "extraordinarily" }.joined(separator: " ")
        let turns = (0..<6).map { turn($0 % 2 == 0 ? "You" : "Priya Raman", Double($0), long) }
        let passages = MeaningPassageBuilder.meeting(filename: "m", date: "d", datetime: "t", title: nil, summary: nil, turns: turns)
        XCTAssertTrue(passages.allSatisfy { MeaningPassageRules.cost($0.text) <= MeaningPassageRules.splitCharacters }, passages.map { "\($0.text.count)" }.joined(separator: ","))
    }

    func testATinyLastWindowJoinsTheOneBeforeIt() {
        let passages = MeaningPassageBuilder.meeting(
            filename: "m", date: "2026-05-04", datetime: "2026-05-04T10:00:00", title: nil, summary: nil,
            turns: [turn("Priya Raman", 0, words(85)), turn("You", 60, "Bye")]
        )
        XCTAssertEqual(passages.count, 1)
        XCTAssertEqual(passages[0].turns.map(\.speaker), ["Priya Raman", "You"])
        XCTAssertTrue(passages[0].text.hasSuffix("\nYou: Bye"))
        XCTAssertEqual(passages[0].speakerWords.map(\.words), [85, 1])
    }

    func testATinyLastPieceOfASplitJoinsThePieceBeforeIt() {
        let pieces = MeaningPassageRules.split(words(161))
        XCTAssertEqual(pieces.count, 1, "one word left over is not dropped")
        XCTAssertEqual(MeaningPassageRules.wordCount(pieces[0]), 161)
    }

    func testShortPassagesLoseUpToFiveHundredthsOfSimilarity() {
        XCTAssertEqual(MeaningPassageRules.shortPenalty(characters: 0), 0.05, accuracy: 1e-9)
        XCTAssertEqual(MeaningPassageRules.shortPenalty(characters: 40), 0.025, accuracy: 1e-9)
        XCTAssertEqual(MeaningPassageRules.shortPenalty(characters: 80), 0, accuracy: 1e-9)
        XCTAssertEqual(MeaningPassageRules.shortPenalty(characters: 900), 0, accuracy: 1e-9)
    }

    func testTheSameTitleAndTextAlwaysNameTheSameVector() {
        func passage(_ text: String, title: String? = nil, filename: String = "a") -> MeaningPassage {
            MeaningPassage(
                kind: .writing, filename: filename, entryId: "x", ordinal: 0, date: "2026-05-04", datetime: "t",
                title: title, text: text, turns: [], isSummary: false, sourceAppName: nil, delivery: nil
            )
        }
        XCTAssertEqual(passage("Draft the hiring plan", filename: "a").contentHash, passage("Draft the hiring plan", filename: "b").contentHash,
                       "where a passage lives does not change its vector")
        XCTAssertNotEqual(passage("Draft the hiring plan").contentHash, passage("Draft the hiring plan!").contentHash)
        XCTAssertNotEqual(passage("Draft the hiring plan").contentHash, passage("Draft the hiring plan", title: "Hiring").contentHash)
    }

    func testStoredTurnsReadBackAsWritten() {
        let turns = [
            MeaningPassage.Turn(speaker: "Priya Raman", start: 12.5, text: "Line one, with a comma"),
            MeaningPassage.Turn(speaker: "You", start: 20, text: "Second line"),
        ]
        XCTAssertEqual(MeaningStore.decodeTurns(MeaningStore.encode(turns)), turns)
    }
}

/// Promise: vectors are compared as unit length, and anything that is not a
/// usable vector of the expected size is rejected rather than stored.
final class VectorMathTests: XCTestCase {
    func testBlobRoundTrip() {
        let v: [Float] = [0.1, -2.0, 3.5, 0.0, 42.25]
        XCTAssertEqual(VectorMath.vector(from: VectorMath.blob(from: v)), v)
    }

    func testNormalizedIsUnitLengthAndZeroStaysZero() {
        let v = VectorMath.normalized([3, 4])
        XCTAssertEqual(VectorMath.dot(v, v), 1.0, accuracy: 1e-5)
        XCTAssertEqual(VectorMath.normalized([0, 0, 0]), [0, 0, 0])
    }

    func testCheckedRejectsWrongSizeNonFiniteAndZeroVectors() {
        XCTAssertNil(VectorMath.checked([1, 0], dimensions: 3))
        XCTAssertNil(VectorMath.checked([1, .nan, 0], dimensions: 3))
        XCTAssertNil(VectorMath.checked([1, .infinity, 0], dimensions: 3))
        XCTAssertNil(VectorMath.checked([0, 0, 0], dimensions: 3))
        let unit = try? XCTUnwrap(VectorMath.checked([0, 3, 4], dimensions: 3))
        XCTAssertEqual(unit?[1] ?? 0, 0.6, accuracy: 1e-6)
    }

    func testMatrixDotsEqualOneDotPerRow() {
        let rows: [[Float]] = [[1, 0, 0], [0, 1, 0], [0.6, 0.8, 0]]
        let query: [Float] = [0.6, 0.8, 0]
        let dots = VectorMath.dots(matrix: rows.flatMap { $0 }, rows: 3, dimensions: 3, query: query)
        XCTAssertEqual(dots.count, 3)
        for (index, row) in rows.enumerated() {
            XCTAssertEqual(dots[index], VectorMath.dot(row, query), accuracy: 1e-6)
        }
    }
}

/// Promise: one list across kinds is ordered by score, then match strength,
/// then newer first, comparing local meeting times and UTC entry times as
/// real instants.
final class SearchOrderingTests: XCTestCase {
    func testOrderingIsScoreThenStrengthThenNewerAcrossKinds() {
        let zone = TimeZone(secondsFromGMT: -4 * 3600)!
        func ranked(_ id: String, kind: ContextKind, score: Double, strength: Double, datetime: String) -> RankedSearchItem {
            RankedSearchItem(
                group: ContextSearchGroup(kind: kind, title: id, filename: id, entryId: nil, date: "", datetime: datetime, snippets: []),
                score: score, strength: strength
            )
        }
        let sorted = SearchOrdering.sorted([
            ranked("weak-new", kind: .dictation, score: 0.4, strength: 9, datetime: "2026-10-09T00:00:00.000Z"),
            // A local wall-clock meeting half an hour after a UTC note.
            ranked("note", kind: .dictation, score: 1, strength: 2, datetime: "2026-10-07T00:30:00.000Z"),
            ranked("meeting", kind: .meeting, score: 1, strength: 2, datetime: "2026-10-06T21:00:00"),
            ranked("strong", kind: .writing, score: 1, strength: 5, datetime: "2026-01-01T00:00:00.000Z"),
        ], timeZone: zone)
        XCTAssertEqual(sorted.map(\.group.filename), ["strong", "meeting", "note", "weak-new"])
    }
}
