import XCTest
@testable import transcripted_mcp

/// Promise: a query word can match a named speaker of a meeting, so a person's
/// name finds the meetings they spoke in even when nobody said the name.
/// Generic labels ("You", "Speaker 2", "Unknown") and app names never match.
/// A speaker filter only applies to meetings, and the reply says so when it
/// leaves nothing to search.
final class SearchSpeakerLabelTests: WordSearchFixtureCase {
    private let priyaMeeting = "Call_2026-05-04_10-00-00"
    private let jennyMeeting = "Call_2026-05-05_10-00-00"

    private func writeKilnMeetings() throws {
        try writeMeeting(
            priyaMeeting,
            date: "2026-05-04T10:00:00-0500",
            speakers: [("mic_0", "You", nil), ("system_0", "Priya Raman", nil)],
            utterances: [
                ("mic_0", 0, 5, "Morning, how is the studio?"),
                ("system_0", 5, 10, "The kiln is finally ready for Thursday"),
            ]
        )
        // Newer, so recency cannot explain the order.
        try writeMeeting(
            jennyMeeting,
            date: "2026-05-05T10:00:00-0500",
            utterances: [("system_0", 0, 5, "The kiln needs a new shelf")]
        )
    }

    func testANamedSpeakerIsFoundByNameAlone() throws {
        try writeKilnMeetings()
        let index = try makeIndex()

        let result = try search(index, "Priya", kind: .meeting)
        XCTAssertEqual(identities(result), [priyaMeeting])
        let snippets = try XCTUnwrap(result.results.first?.snippets)
        XCTAssertFalse(snippets.isEmpty)
        XCTAssertTrue(snippets.allSatisfy { $0.speaker == "Priya Raman" }, "the snippets are her turns")
    }

    func testANameAndATopicTogetherRankThatPersonsMeetingFirst() throws {
        try writeKilnMeetings()
        let index = try makeIndex()

        let result = try search(index, "what did Priya say about the kiln")
        XCTAssertEqual(identities(result), [priyaMeeting, jennyMeeting])
        XCTAssertEqual(Set(result.results.first?.matchedTerms ?? []), ["priya", "kiln"])
        XCTAssertGreaterThan(result.results[0].score ?? 0, result.results[1].score ?? 1)
    }

    func testGenericSpeakerLabelsNeverMatch() throws {
        try writeMeeting(
            "Call_2026-05-06_10-00-00",
            date: "2026-05-06T10:00:00-0500",
            speakers: [("mic_0", "You", nil), ("system_0", "Speaker 2", nil), ("system_1", "Unknown", nil)],
            utterances: [
                ("system_0", 0, 5, "The kiln is warm"),
                ("system_1", 5, 10, "Shelves arrive Monday"),
            ]
        )
        let index = try makeIndex()

        for query in ["speaker", "unknown", "Speaker 2"] {
            XCTAssertTrue(try search(index, query).results.isEmpty, query)
        }
    }

    func testAppNamesNeverMatch() throws {
        try writeDictations(["Moved the logo two pixels left"], app: "Figma")
        let index = try makeIndex()

        XCTAssertTrue(try search(index, "figma").results.isEmpty)
    }

    func testASpeakerFilterOnDictationSaysNothingWasSearched() throws {
        try writeDictations(["lighthouse photos for Jenny"])
        let index = try makeIndex()

        let result = try search(index, "lighthouse", speaker: "Jenny", kind: .dictation)
        XCTAssertTrue(result.results.isEmpty)
        XCTAssertEqual(result.missingTerms, [], "nothing was searched, so nothing is known to be missing")
        let note = try XCTUnwrap(result.note)
        XCTAssertTrue(note.contains("meeting turns only"), note)
        XCTAssertFalse(note.contains("meaning index"), note)
        XCTAssertFalse(note.contains("No capture"), note)
    }

    func testASpeakerFilterWithMeetingsTurnedOffDoesNotSendTheAgentToMeetings() throws {
        try writeDictations(["lighthouse photos for Jenny"])
        let index = try makeIndex()

        let result = try index.searchContext(
            query: "lighthouse", speaker: "Jenny", kind: .all, dateFrom: nil, dateTo: nil,
            mode: .lexical, enabledKinds: [.dictation, .writing]
        )
        XCTAssertTrue(result.results.isEmpty)
        let note = try XCTUnwrap(result.note)
        XCTAssertTrue(note.contains("meetings are turned off"), note)
        XCTAssertTrue(note.contains("Drop speaker"), note)
        XCTAssertFalse(note.contains("search meetings"), note)
    }
}
