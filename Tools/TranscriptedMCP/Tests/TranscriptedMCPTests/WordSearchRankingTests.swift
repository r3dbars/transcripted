import XCTest
@testable import transcripted_mcp

/// Promises about which captures a word search returns, in what order, and
/// what the counts and match labels say. Everything runs in lexical mode
/// against real Markdown fixtures in a temp library.
final class WordSearchRankingTests: XCTestCase {
    private var tempDir: URL!
    private var captureDir: URL!
    private var indexDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = makeTempDir()
        captureDir = tempDir.appendingPathComponent("captures", isDirectory: true)
        indexDir = tempDir.appendingPathComponent("index", isDirectory: true)
        try! FileManager.default.createDirectory(at: captureDir, withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: indexDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        removeTempDir(tempDir)
        tempDir = nil
        captureDir = nil
        indexDir = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeIndex() throws -> TranscriptIndex {
        let index = try TranscriptIndex(indexDir: indexDir)
        try index.reconcile(meetingDirs: [captureDir], dictationDirs: [captureDir], writingDirs: [captureDir])
        return index
    }

    private func search(
        _ index: TranscriptIndex,
        _ query: String,
        speaker: String? = nil,
        kind: ContextKind = .all,
        dateFrom: String? = nil,
        dateTo: String? = nil,
        maxItems: Int = 10
    ) throws -> ContextSearchResult {
        try index.searchContext(
            query: query,
            speaker: speaker,
            kind: kind,
            dateFrom: dateFrom,
            dateTo: dateTo,
            maxItems: maxItems,
            mode: .lexical
        )
    }

    /// A stable identity for one result: the entry id for day-file entries,
    /// the filename for meetings.
    private func identities(_ groups: [ContextSearchGroup]) -> [String] {
        groups.map { $0.entryId ?? $0.filename }
    }

    private func dictationID(_ date: String, _ offset: Int) -> String {
        "dictation-\(date.replacingOccurrences(of: "-", with: ""))-0915\(String(format: "%02d", offset))-000"
    }

    /// One dictation day file; entry `i` is captured at 09:15:<i>.
    private func writeDictations(_ texts: [String], date: String = "2026-04-07") throws {
        var entries: [(id: String, createdAt: String, title: String, text: String, sourceAppName: String, delivery: String)] = []
        for (offset, text) in texts.enumerated() {
            entries.append((
                dictationID(date, offset),
                "\(date)T09:15:\(String(format: "%02d", offset))-0500",
                "Note \(offset)",
                text,
                "Notes",
                "pasted"
            ))
        }
        try writeFixture(
            makeDictationDayJSON(date: date, markdownFilename: "Dictations_\(date).md", entries: entries),
            filename: "Dictations_\(date)",
            to: captureDir
        )
    }

    private func writingID(_ offset: Int) -> String {
        "writing-20260925-1042\(String(format: "%02d", offset))-001"
    }

    /// One writing day file (2026-09-25); entry `i` is captured at 15:42:<i>Z.
    private func writeWriting(_ texts: [String]) throws {
        var entries: [WritingFixtureEntry] = []
        for (offset, text) in texts.enumerated() {
            let words = text.split(whereSeparator: \.isWhitespace).count
            entries.append((
                writingID(offset),
                "2026-09-25T15:42:\(String(format: "%02d", offset)).000Z",
                "10:42 AM - Draft \(offset)",
                "Notes",
                nil,
                words,
                text.count,
                0,
                text
            ))
        }
        try writeFixture(makeWritingDayMarkdown(date: "2026-09-25", entries: entries), filename: "Writing_2026-09-25", to: captureDir)
    }

    private func writeMeeting(
        _ filename: String,
        date: String,
        durationSeconds: Int = 1800,
        speakers: [(id: String, name: String, persistentId: String?)] = [("mic_0", "You", nil), ("system_0", "Jenny Wen", nil)],
        utterances: [(speakerId: String, start: Double, end: Double, text: String)]
    ) throws {
        try writeFixture(
            makeFixtureJSON(date: date, durationSeconds: durationSeconds, speakers: speakers, utterances: utterances),
            filename: filename,
            to: captureDir
        )
    }

    // MARK: - 6. A plain question finds content-word matches

    func testPlainQuestionFindsCaptureSharingOnlyItsContentWords() throws {
        try writeDictations([
            "Priya confirmed warehouse lease extension",
            "Marcus repainted his bicycle",
        ])
        let index = try makeIndex()

        let result = try search(index, "what did Priya say about the warehouse lease?")
        XCTAssertEqual(identities(result.results).first, dictationID("2026-04-07", 0))
        XCTAssertFalse(identities(result.results).contains(dictationID("2026-04-07", 1)))
    }

    // MARK: - 7. Words together beat words scattered across a long recording

    func testShortCaptureWithAllWordsTogetherOutranksLongRecordingWithWordsFarApart() throws {
        try writeMeeting("Call_2026-03-20_10-00-00", date: "2026-03-20T10:00:00-0500", utterances: [
            ("system_0", 0, 5, "Marcus moved the kiln firing schedule to Thursday"),
        ])
        let long = makeSequentialUtterances(count: 400) { turn in
            switch turn {
            case 12: return "The kiln in the back room is old"
            case 190: return "Firing staff is never easy for anyone"
            case 377: return "Our schedule for the holidays is open"
            default: return "We went around the room and shared updates number \(turn)"
            }
        }
        // The long recording is newer, so a recency tie-break cannot help the short one.
        try writeMeeting("Call_2026-03-25_10-00-00", date: "2026-03-25T10:00:00-0500", durationSeconds: 4_000, utterances: long)
        let index = try makeIndex()

        let result = try search(index, "kiln firing schedule", kind: .meeting)
        XCTAssertEqual(result.results.first?.filename, "Call_2026-03-20_10-00-00")
        // The long recording holds every word, just never together: it is a
        // match, scored by its best passage, so it ranks below.
        let short = try XCTUnwrap(result.results.first)
        let scattered = try XCTUnwrap(result.results.first { $0.filename == "Call_2026-03-25_10-00-00" }, "the long recording still matches")
        XCTAssertLessThan(scattered.score ?? 1, short.score ?? 0)
        XCTAssertEqual(scattered.matchedTerms?.count, 1, "no passage of the long recording holds two of the words")
    }

    // MARK: - 8. Order is stable across count

    func testFirstResultsAreTheSameWhateverCountIsAskedFor() throws {
        try writeDictations([
            "orchard irrigation budget approved by Dana",
            "orchard irrigation pipes arrived",
            "irrigation budget needs a second look",
            "orchard visit next week",
            "orchard irrigation budget, final numbers from Priya",
            "irrigation timer is broken again",
            "orchard budget meeting moved",
        ])
        try writeMeeting("Call_2026-04-01_10-00-00", date: "2026-04-01T10:00:00-0500", utterances: [
            ("system_0", 0, 5, "The orchard irrigation budget is still open"),
            ("mic_0", 5, 10, "Let's revisit the irrigation plan"),
        ])
        try writeMeeting("Call_2026-04-02_10-00-00", date: "2026-04-02T10:00:00-0500", utterances: [
            ("system_0", 0, 5, "Orchard tours start in May"),
        ])
        let index = try makeIndex()

        let three = try search(index, "orchard irrigation budget", maxItems: 3)
        let ten = try search(index, "orchard irrigation budget", maxItems: 10)
        XCTAssertEqual(three.results.count, 3)
        XCTAssertEqual(identities(three.results), Array(identities(ten.results).prefix(3)))
        XCTAssertEqual(three.totalItemsMatched, ten.totalItemsMatched)
    }

    // MARK: - 9. Counts are real

    func testTotalCountsEveryMatchingDictationEntryNotJustTheReturnedPage() throws {
        try writeDictations((0..<12).map { "Sourdough starter check number \($0)" })
        let index = try makeIndex()

        let result = try search(index, "sourdough starter", kind: .dictation, maxItems: 5)
        XCTAssertEqual(result.totalItemsMatched, 12)
        XCTAssertEqual(result.results.count, 5)
        XCTAssertTrue(result.truncated)
    }

    func testTotalCountsEveryMatchingWritingEntryNotJustTheReturnedPage() throws {
        try writeWriting((0..<12).map { "Sourdough starter draft number \($0)" })
        let index = try makeIndex()

        let result = try search(index, "sourdough starter", kind: .writing, maxItems: 5)
        XCTAssertEqual(result.totalItemsMatched, 12)
        XCTAssertEqual(result.results.count, 5)
        XCTAssertTrue(result.truncated)
    }

    func testTotalCountsEveryMatchingItemAcrossKinds() throws {
        try writeDictations((0..<4).map { "Sourdough starter dictation \($0)" })
        try writeWriting((0..<4).map { "Sourdough starter writing \($0)" })
        for day in 1...4 {
            try writeMeeting("Call_2026-05-0\(day)_10-00-00", date: "2026-05-0\(day)T10:00:00-0500", utterances: [
                ("system_0", 0, 5, "The sourdough starter smelled great on day \(day)"),
            ])
        }
        let index = try makeIndex()

        let result = try search(index, "sourdough starter", kind: .all, maxItems: 5)
        XCTAssertEqual(result.totalItemsMatched, 12)
        XCTAssertEqual(result.results.count, 5)
        XCTAssertTrue(result.truncated)
    }

    func testNotTruncatedWhenEveryMatchFits() throws {
        try writeDictations((0..<3).map { "Sourdough starter check number \($0)" })
        let index = try makeIndex()

        let result = try search(index, "sourdough starter", kind: .dictation, maxItems: 5)
        XCTAssertEqual(result.totalItemsMatched, 3)
        XCTAssertEqual(result.results.count, 3)
        XCTAssertFalse(result.truncated)
    }

    // MARK: - 10. One ranked list across kinds

    func testDictationHoldingEveryWordRanksAboveMeetingHoldingOne() throws {
        try writeMeeting("Call_2026-04-09_10-00-00", date: "2026-04-09T10:00:00-0500", utterances: [
            ("system_0", 0, 5, "The greenhouse looked great this morning"),
            ("mic_0", 5, 10, "The greenhouse tomatoes are early"),
        ])
        try writeDictations(["Marcus approved the greenhouse heater replacement"])
        let index = try makeIndex()

        let result = try search(index, "greenhouse heater", kind: .all)
        XCTAssertEqual(result.results.first?.kind, .dictation)
        XCTAssertEqual(result.results.first?.entryId, dictationID("2026-04-07", 0))
        if let meetingRank = result.results.firstIndex(where: { $0.kind == .meeting }) {
            XCTAssertGreaterThan(meetingRank, 0)
        }
    }

    func testDictationHoldingEveryWordRanksAboveNewerMeetingHoldingFewer() throws {
        // Newer than the dictation, so recency cannot explain the order.
        try writeMeeting("Call_2026-04-09_10-00-00", date: "2026-04-09T10:00:00-0500", utterances: [
            ("system_0", 0, 5, "The greenhouse heater rattles at night"),
        ])
        try writeDictations(["Marcus approved the greenhouse heater replacement"])
        let index = try makeIndex()

        let result = try search(index, "greenhouse heater replacement", kind: .all)
        XCTAssertEqual(result.results.map(\.kind), [.dictation, .meeting])
        XCTAssertEqual(result.results.first?.entryId, dictationID("2026-04-07", 0))
        guard result.results.count == 2 else { return }
        XCTAssertGreaterThan(result.results[0].score ?? 0, result.results[1].score ?? 1)
    }

    func testResultsAcrossKindsAreOrderedByScoreDescending() throws {
        try writeMeeting("Call_2026-04-09_10-00-00", date: "2026-04-09T10:00:00-0500", utterances: [
            ("system_0", 0, 5, "The greenhouse heater hums at night"),
        ])
        try writeDictations([
            "Marcus approved the greenhouse heater replacement and new vents",
            "greenhouse vents are stuck",
            "heater vents need cleaning",
        ])
        try writeWriting(["Draft: greenhouse heater vents replacement plan"])
        let index = try makeIndex()

        let result = try search(index, "greenhouse heater vents replacement", kind: .all)
        XCTAssertGreaterThan(result.results.count, 1)
        let scores = result.results.map { $0.score ?? -1 }
        XCTAssertFalse(scores.contains(-1), "every word match carries a score")
        XCTAssertEqual(scores, scores.sorted(by: >), "results must be ordered by score, high to low")
    }

    // MARK: - 11. Gibberish matches nothing

    func testGibberishMatchesNothingAndReportsBothWordsMissing() throws {
        try writeDictations(["Priya confirmed warehouse lease extension"])
        try writeMeeting("Call_2026-04-09_10-00-00", date: "2026-04-09T10:00:00-0500", utterances: [
            ("system_0", 0, 5, "The greenhouse looked great"),
        ])
        let index = try makeIndex()

        let result = try search(index, "zorvex quimblat")
        XCTAssertTrue(result.results.isEmpty)
        XCTAssertEqual(result.matchQuality, "none")
        XCTAssertEqual(result.totalItemsMatched, 0)
        XCTAssertEqual(Set(result.missingTerms), ["zorvex", "quimblat"])
    }

    // MARK: - 12. More shared words rank higher; one shared word still matches

    func testCaptureSharingTwoOfThreeWordsRanksAboveOneSharingOne() throws {
        try writeDictations([
            "the ferry was late again",
            "lighthouse ferry tickets went on sale",
            "Dana baked bread",
            "Marcus fixed the gate",
            "Priya called about the dentist",
        ])
        let index = try makeIndex()

        let result = try search(index, "lighthouse ferry timetable")
        XCTAssertEqual(identities(result.results), [dictationID("2026-04-07", 1), dictationID("2026-04-07", 0)])
        XCTAssertEqual(result.missingTerms, ["timetable"])
    }

    // MARK: - 13. match_quality

    func testMatchQualityIsStrongWhenBestResultHoldsTheWholeQuery() throws {
        try writeDictations(["lighthouse ferry tickets went on sale", "Dana baked bread"])
        let index = try makeIndex()

        let result = try search(index, "lighthouse ferry")
        XCTAssertFalse(result.results.isEmpty)
        XCTAssertEqual(result.matchQuality, "strong")
    }

    func testMatchQualityIsWeakWhenBestResultHoldsLessThanHalfTheQuery() throws {
        try writeDictations(["lighthouse ferry tickets went on sale", "Dana baked bread"])
        let index = try makeIndex()

        // Best result holds 2 of 5 content words.
        let result = try search(index, "lighthouse ferry timetable harbor schooner")
        XCTAssertFalse(result.results.isEmpty, "two shared words should still return the capture")
        XCTAssertEqual(result.matchQuality, "weak")
    }

    func testMatchQualityIsNoneWhenNothingMatches() throws {
        try writeDictations(["Dana baked bread"])
        let index = try makeIndex()

        let result = try search(index, "lighthouse ferry")
        XCTAssertTrue(result.results.isEmpty)
        XCTAssertEqual(result.matchQuality, "none")
    }

    // MARK: - 14. missingTerms respects scope

    func testMissingTermsListsWordsAbsentFromEveryCaptureInScope() throws {
        try writeMeeting("Call_2026-04-09_10-00-00", date: "2026-04-09T10:00:00-0500", utterances: [
            ("system_0", 0, 5, "The lighthouse keeper retired"),
        ])
        try writeDictations(["the ferry was late again"])
        let index = try makeIndex()

        let everything = try search(index, "lighthouse ferry schooner", kind: .all)
        XCTAssertEqual(everything.missingTerms, ["schooner"])

        let meetingsOnly = try search(index, "lighthouse ferry schooner", kind: .meeting)
        XCTAssertEqual(Set(meetingsOnly.missingTerms), ["ferry", "schooner"])

        let dictationsOnly = try search(index, "lighthouse ferry schooner", kind: .dictation)
        XCTAssertEqual(Set(dictationsOnly.missingTerms), ["lighthouse", "schooner"])
    }

    func testMissingTermsRespectsTheDateRange() throws {
        try writeDictations(["the ferry was late again"], date: "2026-04-07")
        try writeDictations(["the lighthouse lamp was replaced"], date: "2026-05-10")
        let index = try makeIndex()

        let may = try search(index, "lighthouse ferry", kind: .dictation, dateFrom: "2026-05-01", dateTo: "2026-05-31")
        XCTAssertEqual(may.missingTerms, ["ferry"])

        let april = try search(index, "lighthouse ferry", kind: .dictation, dateFrom: "2026-04-01", dateTo: "2026-04-30")
        XCTAssertEqual(april.missingTerms, ["lighthouse"])
    }

    // MARK: - 15. score, match, matchedTerms

    func testWordMatchCarriesScoreInRangeWordsLabelAndTheWordsFound() throws {
        try writeDictations([
            "lighthouse ferry tickets went on sale",
            "the lighthouse ferry timetable is posted at the pier",
        ])
        let index = try makeIndex()

        let result = try search(index, "lighthouse ferry timetable")
        XCTAssertEqual(result.results.count, 2)
        for group in result.results {
            let score = try XCTUnwrap(group.score)
            XCTAssertGreaterThanOrEqual(score, 0)
            XCTAssertLessThanOrEqual(score, 1)
            XCTAssertEqual(group.match, .words)
        }
        let full = try XCTUnwrap(result.results.first { $0.entryId == dictationID("2026-04-07", 1) })
        XCTAssertEqual(Set(full.matchedTerms ?? []), ["lighthouse", "ferry", "timetable"])
        let partial = try XCTUnwrap(result.results.first { $0.entryId == dictationID("2026-04-07", 0) })
        XCTAssertEqual(Set(partial.matchedTerms ?? []), ["lighthouse", "ferry"])
        XCTAssertGreaterThan(full.score ?? 0, partial.score ?? 0)
    }

    // MARK: - 16. Writing found by a plain question

    func testWritingIsFoundByAPlainQuestion() throws {
        try writeWriting([
            "Grocery list: oat milk, lemons, rice",
            "Rooftop greenhouse idea: tomato racks along the south wall with a rain barrel",
        ])
        try writeMeeting("Call_2026-09-20_10-00-00", date: "2026-09-20T10:00:00-0500", utterances: [
            ("system_0", 0, 5, "The quarterly report is due Monday"),
        ])
        let index = try makeIndex()

        let result = try search(index, "what was the rooftop greenhouse idea I had?")
        let first = try XCTUnwrap(result.results.first)
        XCTAssertEqual(first.kind, .writing)
        XCTAssertEqual(first.entryId, writingID(1))
    }

    // MARK: - 17. Speaker filter

    func testSpeakerFilterByFirstNameKeepsOnlyThatSpeakersMeetingTurns() throws {
        try writeMeeting("Call_2026-04-09_10-00-00", date: "2026-04-09T10:00:00-0500", utterances: [
            ("system_0", 0, 5, "The lighthouse budget review is next week"),
            ("mic_0", 5, 10, "I can pull the lighthouse permits"),
        ])
        try writeMeeting(
            "Call_2026-04-10_10-00-00",
            date: "2026-04-10T10:00:00-0500",
            speakers: [("mic_0", "You", nil), ("system_0", "Marcus Lee", nil)],
            utterances: [("system_0", 0, 5, "The lighthouse paint is peeling")]
        )
        try writeDictations(["lighthouse photos for Jenny"])
        try writeWriting(["Jenny asked about the lighthouse"])
        let index = try makeIndex()

        let result = try search(index, "lighthouse", speaker: "Jenny", kind: .all)
        XCTAssertEqual(result.results.map(\.filename), ["Call_2026-04-09_10-00-00"])
        let snippets = result.results.flatMap(\.snippets)
        XCTAssertFalse(snippets.isEmpty)
        for snippet in snippets {
            XCTAssertEqual(snippet.speaker, "Jenny Wen")
            XCTAssertFalse(snippet.text.contains("permits"), "the mic turn is not Jenny's")
        }
    }
}
