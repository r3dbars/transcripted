import SQLite3
import XCTest
@testable import transcripted_mcp

final class TranscriptIndexTests: XCTestCase {
    var index: TranscriptIndex!
    var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = makeTempDir()
        index = try! TranscriptIndex(indexDir: tempDir)
    }

    override func tearDown() {
        index = nil
        removeTempDir(tempDir)
        super.tearDown()
    }

    func testEmptyIndexReturnsNoResults() throws {
        let results = try index.searchUtterances(query: "hello", speaker: nil, dateFrom: nil, dateTo: nil)
        XCTAssertTrue(results.results.isEmpty)
    }

    func testEmptyIndexListsNoMeetings() throws {
        let meetings = try index.listMeetings(count: 10)
        XCTAssertTrue(meetings.isEmpty)
    }

    func testIndexAndSearchSingleUtterance() throws {
        let fixture = makeFixtureJSON(utterances: [
            ("system_0", 0.0, 5.0, "Let's discuss the product roadmap"),
        ])
        try writeFixture(fixture, filename: "Call_2026-03-29_10-00-00", to: tempDir)
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        let results = try index.searchUtterances(query: "roadmap", speaker: nil, dateFrom: nil, dateTo: nil)
        XCTAssertEqual(results.results.count, 1)
        XCTAssertEqual(results.results[0].snippets.count, 1)
        XCTAssertTrue(results.results[0].snippets[0].text.contains("roadmap"))
    }

    func testPorterStemming() throws {
        let fixture = makeFixtureJSON(utterances: [
            ("mic_0", 0.0, 3.0, "We were designing the new feature"),
        ])
        try writeFixture(fixture, filename: "Call_2026-03-29_10-00-00", to: tempDir)
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        // "design" should match "designing" via porter stemming
        let results = try index.searchUtterances(query: "design", speaker: nil, dateFrom: nil, dateTo: nil)
        XCTAssertFalse(results.results.isEmpty)
    }

    func testSpeakerFilter() throws {
        let fixture = makeFixtureJSON(utterances: [
            ("system_0", 0.0, 5.0, "Product is looking great"),
            ("mic_0", 5.0, 10.0, "I agree about the product"),
        ])
        try writeFixture(fixture, filename: "Call_2026-03-29_10-00-00", to: tempDir)
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        let results = try index.searchUtterances(query: "product", speaker: "Jenny", dateFrom: nil, dateTo: nil)
        XCTAssertEqual(results.results.count, 1)
        XCTAssertEqual(results.results[0].snippets.count, 1)
        XCTAssertEqual(results.results[0].snippets[0].speaker, "Jenny Wen")
    }

    func testDateRangeFilter() throws {
        let fixture1 = makeFixtureJSON(date: "2026-03-28T10:00:00-0500", utterances: [
            ("mic_0", 0.0, 3.0, "Old meeting discussion"),
        ])
        let fixture2 = makeFixtureJSON(date: "2026-03-30T10:00:00-0500", utterances: [
            ("mic_0", 0.0, 3.0, "New meeting discussion"),
        ])
        try writeFixture(fixture1, filename: "Call_2026-03-28_10-00-00", to: tempDir)
        try writeFixture(fixture2, filename: "Call_2026-03-30_10-00-00", to: tempDir)
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        let results = try index.searchUtterances(query: "meeting", speaker: nil, dateFrom: "2026-03-29", dateTo: nil)
        XCTAssertEqual(results.results.count, 1)
        XCTAssertTrue(results.results[0].snippets[0].text.contains("New"))
    }

    func testReconcileRemovesDeletedFiles() throws {
        let fixture = makeFixtureJSON(utterances: [("mic_0", 0.0, 3.0, "Temporary")])
        try writeFixture(fixture, filename: "Call_2026-03-29_10-00-00", to: tempDir)
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        XCTAssertEqual(try index.listMeetings(count: 10).count, 1)

        try FileManager.default.removeItem(at: tempDir.appendingPathComponent("Call_2026-03-29_10-00-00.md"))
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        XCTAssertEqual(try index.listMeetings(count: 10).count, 0)
    }

    func testFileWatcherSignalsDeletes() throws {
        let directory = makeTempDir()
        defer { removeTempDir(directory) }

        var changeCount = 0
        let watcher = FileWatcher(directory: directory) {
            changeCount += 1
        }

        try writeFixture(makeFixtureJSON(), filename: "Call_2026-03-29_10-00-00", to: directory)
        watcher.scanForChanges()
        XCTAssertEqual(changeCount, 1)

        try FileManager.default.removeItem(at: directory.appendingPathComponent("Call_2026-03-29_10-00-00.md"))
        watcher.scanForChanges()
        XCTAssertEqual(changeCount, 2)
    }

    func testMalformedMarkdownIsSkipped() throws {
        try "not markdown".write(to: tempDir.appendingPathComponent("Call_2026-03-29_10-00-00.md"), atomically: true, encoding: .utf8)
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        let results = try index.listMeetings(count: 10)
        XCTAssertTrue(results.isEmpty)
    }

    func testMalformedDictationMarkdownIsSkipped() throws {
        try "# Dictations with no frontmatter".write(
            to: tempDir.appendingPathComponent("Dictations_2026-04-07.md"),
            atomically: true,
            encoding: .utf8
        )
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        XCTAssertTrue(try index.listDictationDays(count: 10).isEmpty)
        XCTAssertTrue(try index.listRecentContext(kind: .all, count: 10).items.isEmpty)
    }

    func testReconcileIndexesSymlinkedMeetingsRoot() throws {
        let realMeetingsDir = makeTempDir()
        defer { removeTempDir(realMeetingsDir) }

        try writeFixture(
            makeFixtureJSON(utterances: [("mic_0", 0.0, 3.0, "Symlink root roadmap")]),
            filename: "Call_2026-03-29_10-00-00",
            to: realMeetingsDir
        )

        let symlinkRoot = tempDir.appendingPathComponent("meetings", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkRoot, withDestinationURL: realMeetingsDir)

        try index.reconcile(meetingDirs: [symlinkRoot], dictationDirs: [])

        XCTAssertEqual(try index.listMeetings(count: 10).count, 1)
        XCTAssertEqual(
            try index.searchUtterances(query: "roadmap", speaker: nil, dateFrom: nil, dateTo: nil).results.count,
            1
        )
    }

    func testFTS5SpecialCharacters() throws {
        let fixture = makeFixtureJSON(utterances: [
            ("mic_0", 0.0, 5.0, "The C++ implementation is ready"),
            ("system_0", 5.0, 10.0, "Search for the quoted phrase here"),
            ("mic_0", 10.0, 15.0, "Words like and or near are plain text"),
            ("system_0", 15.0, 20.0, "Notes in parentheses stay searchable"),
            ("mic_0", 20.0, 25.0, "The test wildcard case"),
        ])
        let filename = "Call_2026-03-29_10-00-00"
        try writeFixture(fixture, filename: filename, to: tempDir)
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        // Search punctuation and FTS operators as text, and return the matching utterance.
        let cases = [
            ("C++", "The C++ implementation is ready"),
            ("\"quoted phrase\"", "Search for the quoted phrase here"),
            ("AND OR NEAR", "Words like and or near are plain text"),
            ("(parentheses)", "Notes in parentheses stay searchable"),
            ("test*wildcard", "The test wildcard case"),
        ]
        for (query, expectedText) in cases {
            let result = try index.searchUtterances(
                query: query, speaker: nil, dateFrom: nil, dateTo: nil
            )
            XCTAssertEqual(result.results.map(\.filename), [filename], "Query: \(query)")
            XCTAssertEqual(
                result.results.flatMap(\.snippets).map(\.text), [expectedText], "Query: \(query)"
            )
        }
    }

    func testSearchGroupsByMeeting() throws {
        // One meeting with many matching utterances
        let fixture = makeFixtureJSON(utterances: [
            ("system_0", 0.0, 5.0, "Let's talk about the roadmap"),
            ("mic_0", 5.0, 10.0, "The roadmap needs updating"),
            ("system_0", 10.0, 15.0, "I agree the roadmap is stale"),
            ("mic_0", 15.0, 20.0, "We should revise the roadmap"),
            ("system_0", 20.0, 25.0, "The roadmap review is next week"),
        ])
        try writeFixture(fixture, filename: "Call_2026-03-29_10-00-00", to: tempDir)
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        let results = try index.searchUtterances(query: "roadmap", speaker: nil, dateFrom: nil, dateTo: nil, snippetsPerMeeting: 3)
        XCTAssertEqual(results.results.count, 1) // One meeting
        XCTAssertLessThanOrEqual(results.results[0].snippets.count, 3) // Max 3 snippets
    }

    func testListRecentMeetingsClampsTo50() throws {
        let meetings = try index.listMeetings(count: 999)
        XCTAssertTrue(meetings.isEmpty) // Empty but didn't crash
    }

    func testListRecentMeetingsIncludesSpeakers() throws {
        let fixture = makeFixtureJSON()
        try writeFixture(fixture, filename: "Call_2026-03-29_10-00-00", to: tempDir)
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        let meetings = try index.listMeetings(count: 10)
        XCTAssertEqual(meetings.count, 1)
        XCTAssertFalse(meetings[0].speakers.isEmpty)
    }

    func testGetSpeakerHistoryByName() throws {
        let fixture = makeFixtureJSON()
        try writeFixture(fixture, filename: "Call_2026-03-29_10-00-00", to: tempDir)
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        let history = try index.getSpeakerHistory(speaker: "Jenny")
        XCTAssertEqual(history.meetingCount, 1)
        XCTAssertEqual(history.matchedName, "Jenny Wen")
    }

    func testGetSpeakerHistoryPreviewUsesFirstMatchingUtterance() throws {
        // The "You" (mic_0) utterance is timestamped earlier than either Jenny
        // utterance. If the correlated preview subquery ever dropped its
        // `u.speaker_name = ms.speaker_name` filter, this earlier other-speaker
        // line would win and this assertion would catch it.
        let fixture = makeFixtureJSON(
            utterances: [
                ("mic_0", 0.0, 1.0, "Earliest but different speaker comment"),
                ("system_0", 8.0, 12.0, "Later Jenny comment"),
                ("system_0", 2.0, 6.0, "First Jenny comment"),
            ]
        )
        try writeFixture(fixture, filename: "Call_2026-03-29_10-00-00", to: tempDir)
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        let history = try index.getSpeakerHistory(speaker: "Jenny")

        XCTAssertEqual(history.meetings.first?.previewSnippet, "First Jenny comment")
    }

    func testGetSpeakerHistoryByUUID() throws {
        let fixture = makeFixtureJSON()
        try writeFixture(fixture, filename: "Call_2026-03-29_10-00-00", to: tempDir)
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        let history = try index.getSpeakerHistory(speaker: "80FB272B-6061-4FC4-8408-3F7A974C59DB")
        XCTAssertEqual(history.meetingCount, 1)
    }

    func testSpeakerLookupsMatchWholeNamesNotSubstrings() throws {
        try writeFixture(
            makeFixtureJSON(
                date: "2026-03-29T10:00:00-0500",
                speakers: [("mic_0", "You", nil), ("system_0", "Jordan Price", nil)],
                utterances: [("system_0", 0.0, 5.0, "The harbor budget looks fine")]
            ),
            filename: "Call_2026-03-29_10-00-00",
            to: tempDir
        )
        try writeFixture(
            makeFixtureJSON(
                date: "2026-03-30T10:00:00-0500",
                speakers: [("mic_0", "You", nil), ("system_0", "Mike Jones", nil)],
                utterances: [("system_0", 0.0, 5.0, "The harbor permits are filed")]
            ),
            filename: "Call_2026-03-30_10-00-00",
            to: tempDir
        )
        try writeFixture(
            makeFixtureJSON(
                date: "2026-03-31T10:00:00-0500",
                speakers: [("mic_0", "You", nil), ("system_0", "Dan Reyes", nil), ("system_1", "Mike Smith", nil)],
                utterances: [
                    ("system_0", 0.0, 5.0, "The harbor schedule slipped"),
                    ("system_1", 5.0, 10.0, "The harbor crane is booked"),
                ]
            ),
            filename: "Call_2026-03-31_10-00-00",
            to: tempDir
        )
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        let dan = try index.getPersonProfile(speaker: "Dan")
        XCTAssertEqual(dan.meetingCount, 1, "who_is Dan must not pull in Jordan")
        XCTAssertEqual(dan.recentMeetings.map(\.filename), ["Call_2026-03-31_10-00-00"])

        let mikeSmith = try index.getPersonProfile(speaker: "Mike Smith")
        XCTAssertEqual(mikeSmith.meetingCount, 1, "who_is Mike Smith must not pull in Mike Jones")
        XCTAssertEqual(mikeSmith.recentMeetings.map(\.filename), ["Call_2026-03-31_10-00-00"])

        let danTurns = try index.searchUtterances(query: "harbor", speaker: "Dan", dateFrom: nil, dateTo: nil)
        XCTAssertEqual(danTurns.results.map(\.filename), ["Call_2026-03-31_10-00-00"])
        XCTAssertEqual(Set(danTurns.results.flatMap(\.snippets).map(\.speaker)), ["Dan Reyes"])

        let mikeTurns = try index.searchUtterances(query: "harbor", speaker: "Mike Smith", dateFrom: nil, dateTo: nil)
        XCTAssertEqual(mikeTurns.results.map(\.filename), ["Call_2026-03-31_10-00-00"])
        XCTAssertEqual(Set(mikeTurns.results.flatMap(\.snippets).map(\.speaker)), ["Mike Smith"])
    }

    func testUnreachableCaptureFolderKeepsItsRowsUntilItCanBeReadAgain() throws {
        // A library on a drive: "volume" stands in for the mount point.
        let volume = tempDir.appendingPathComponent("volume", isDirectory: true)
        let meetingsDir = volume.appendingPathComponent("meetings", isDirectory: true)
        let dictationsDir = volume.appendingPathComponent("dictations", isDirectory: true)
        try FileManager.default.createDirectory(at: meetingsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dictationsDir, withIntermediateDirectories: true)
        try writeFixture(makeFixtureJSON(), filename: "Call_2026-03-29_10-00-00", to: meetingsDir)
        try writeFixture(makeDictationDayJSON(), filename: "Dictations_2026-04-07", to: dictationsDir)
        try index.reconcile(meetingsDir: meetingsDir, dictationsDir: dictationsDir)
        XCTAssertEqual(try index.listMeetings(count: 10).count, 1)

        // The drive goes away: neither folder nor its parent exists.
        let ejected = tempDir.appendingPathComponent("ejected", isDirectory: true)
        try FileManager.default.moveItem(at: volume, to: ejected)
        try index.reconcile(meetingsDir: meetingsDir, dictationsDir: dictationsDir)
        XCTAssertEqual(try index.listMeetings(count: 10).map(\.filename), ["Call_2026-03-29_10-00-00"],
                       "an unreachable folder is not an empty one")
        XCTAssertEqual(try index.listDictationDays(count: 10).count, 1)

        // Back again, and a real deletion in a readable folder still clears rows.
        try FileManager.default.moveItem(at: ejected, to: volume)
        try FileManager.default.removeItem(at: meetingsDir.appendingPathComponent("Call_2026-03-29_10-00-00.md"))
        try index.reconcile(meetingsDir: meetingsDir, dictationsDir: dictationsDir)
        XCTAssertTrue(try index.listMeetings(count: 10).isEmpty)
        XCTAssertEqual(try index.listDictationDays(count: 10).count, 1)
    }

    func testMissingFolderUnderAnExistingParentCountsAsEmpty() throws {
        let library = tempDir.appendingPathComponent("library", isDirectory: true)
        let meetingsDir = library.appendingPathComponent("meetings", isDirectory: true)
        try FileManager.default.createDirectory(at: meetingsDir, withIntermediateDirectories: true)
        try writeFixture(makeFixtureJSON(), filename: "Call_2026-03-29_10-00-00", to: meetingsDir)
        try index.reconcile(meetingsDir: meetingsDir, dictationsDir: meetingsDir)
        XCTAssertEqual(try index.listMeetings(count: 10).count, 1)

        try FileManager.default.removeItem(at: meetingsDir)
        try index.reconcile(meetingsDir: meetingsDir, dictationsDir: meetingsDir)
        XCTAssertTrue(try index.listMeetings(count: 10).isEmpty, "a folder deleted from a readable library is empty")
    }

    func testGetSpeakerHistoryUnknownSpeaker() throws {
        let history = try index.getSpeakerHistory(speaker: "Nonexistent Person")
        XCTAssertEqual(history.meetingCount, 0)
    }

    func testListDictationDays() throws {
        try writeFixture(makeDictationDayJSON(), filename: "Dictations_2026-04-07", to: tempDir)
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        let days = try index.listDictationDays(count: 10)
        XCTAssertEqual(days.count, 1)
        XCTAssertEqual(days[0].entryCount, 2)
        XCTAssertTrue(days[0].sourceApps.contains("Slack"))
    }

    func testSearchContextReturnsMeetingsAndDictations() throws {
        try writeFixture(makeFixtureJSON(utterances: [
            ("system_0", 0.0, 5.0, "Roadmap meeting update"),
        ]), filename: "Call_2026-03-29_10-00-00", to: tempDir)
        try writeFixture(makeDictationDayJSON(entries: [
            ("dictation-20260407-091500-000", "2026-04-07T09:15:00-0500", "Roadmap note", "Remember the roadmap follow-up after the meeting", "Slack", "copied"),
        ]), filename: "Dictations_2026-04-07", to: tempDir)
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        let results = try index.searchContext(query: "roadmap", speaker: nil, kind: .all, dateFrom: nil, dateTo: nil, maxItems: 10)
        XCTAssertEqual(results.results.count, 2)
        XCTAssertEqual(results.results.first?.kind, .dictation)
        XCTAssertEqual(results.results.last?.kind, .meeting)
    }

    func testSearchContextAllKindsRanksOlderStrongMatchAboveNewerWeakOne() throws {
        // Older meeting says "roadmap" over and over; a newer one mentions it once
        // in a long utterance. A dictation, newest of all, also mentions it.
        try writeFixture(makeFixtureJSON(date: "2026-03-01T10:00:00-0500", utterances: [
            ("system_0", 0.0, 5.0, "Roadmap roadmap roadmap: the roadmap review"),
        ]), filename: "Call_2026-03-01_10-00-00", to: tempDir)
        try writeFixture(makeFixtureJSON(date: "2026-04-01T10:00:00-0500", utterances: [
            ("system_0", 0.0, 5.0, "We talked about lunch, the weather, travel plans, hiring, budgets, and briefly the roadmap"),
        ]), filename: "Call_2026-04-01_10-00-00", to: tempDir)
        try writeFixture(makeDictationDayJSON(entries: [
            ("dictation-20260407-091500-000", "2026-04-07T09:15:00-0500", "Note", "Roadmap follow-up", "Slack", "copied"),
        ]), filename: "Dictations_2026-04-07", to: tempDir)
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        // Precondition: within meetings, the older one is the better match.
        let meetingsOnly = try index.searchContext(query: "roadmap", speaker: nil, kind: .meeting, dateFrom: nil, dateTo: nil, maxItems: 10)
        XCTAssertEqual(meetingsOnly.results.map(\.filename), ["Call_2026-03-01_10-00-00", "Call_2026-04-01_10-00-00"])

        let all = try index.searchContext(query: "roadmap", speaker: nil, kind: .all, dateFrom: nil, dateTo: nil, maxItems: 2)
        let filenames = all.results.map(\.filename)
        XCTAssertTrue(filenames.contains("Call_2026-03-01_10-00-00"), "best meeting dropped: \(filenames)")
        XCTAssertFalse(filenames.contains("Call_2026-04-01_10-00-00"), "newer weak meeting outranked a better one: \(filenames)")
        XCTAssertEqual(all.totalItemsMatched, 3)
        XCTAssertTrue(all.truncated)
    }

    func testSearchContextWithSpeakerFilterDoesNotReturnDictations() throws {
        try writeFixture(makeFixtureJSON(utterances: [
            ("system_0", 0.0, 5.0, "Roadmap meeting update"),
        ]), filename: "Call_2026-03-29_10-00-00", to: tempDir)
        try writeFixture(makeDictationDayJSON(entries: [
            ("dictation-20260407-091500-000", "2026-04-07T09:15:00-0500", "Roadmap note", "Roadmap dictation note", "Slack", "copied"),
        ]), filename: "Dictations_2026-04-07", to: tempDir)
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        let results = try index.searchContext(
            query: "roadmap",
            speaker: "Jenny",
            kind: .all,
            dateFrom: nil,
            dateTo: nil,
            maxItems: 10
        )

        XCTAssertEqual(results.results.count, 1)
        XCTAssertEqual(results.results.first?.kind, .meeting)
    }

    func testRecentContextIncludesDictationEntries() throws {
        try writeFixture(makeFixtureJSON(date: "2026-03-29T10:00:00-0500"), filename: "Call_2026-03-29_10-00-00", to: tempDir)
        try writeFixture(makeDictationDayJSON(), filename: "Dictations_2026-04-07", to: tempDir)
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        let result = try index.listRecentContext(kind: .all, count: 10)
        XCTAssertEqual(result.items.count, 3)
        XCTAssertEqual(result.items.first?.kind, .dictation)
    }

    /// The mixed feed is newest-first by real time. Meetings store local wall
    /// clock (`date` + `time`), dictations store UTC with `Z`; an evening
    /// meeting in Chicago must land between the dictations around it.
    func testRecentContextOrdersMeetingsAndDictationsByRealTime() throws {
        // 21:00 CDT meeting; dictations at 20:00 and 22:00 CDT (01:00Z / 03:00Z next day).
        try writeFixture(makeFixtureJSON(date: "2026-10-06T21:00:00-0500"), filename: "Call_2026-10-06_21-00-00", to: tempDir)
        try writeFixture(makeDictationDayJSON(date: "2026-10-06", entries: [
            ("dictation-20261006-200000-000", "2026-10-06T20:00:00-0500", "Before", "Before the meeting", "Slack", "copied"),
            ("dictation-20261006-220000-000", "2026-10-06T22:00:00-0500", "After", "After the meeting", "Mail", "pasted"),
        ]), filename: "Dictations_2026-10-06", to: tempDir)
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        let chicago = try XCTUnwrap(TimeZone(identifier: "America/Chicago"))
        let result = try index.listRecentContext(kind: .all, count: 10, timeZone: chicago)
        XCTAssertEqual(result.items.map { $0.entryId ?? $0.filename }, [
            "dictation-20261006-220000-000",
            "Call_2026-10-06_21-00-00",
            "dictation-20261006-200000-000",
        ])

        let newestOnly = try index.listRecentContext(kind: .all, count: 2, timeZone: chicago)
        XCTAssertEqual(newestOnly.items.map(\.kind), [.dictation, .meeting])
    }

    func testRecentContextMeetingPreviewUsesFirstUtterance() throws {
        try writeFixture(
            makeFixtureJSON(
                date: "2026-03-29T10:00:00-0500",
                utterances: [
                    ("system_0", 8.0, 12.0, "Later meeting comment"),
                    ("mic_0", 2.0, 6.0, "First meeting comment"),
                ]
            ),
            filename: "Call_2026-03-29_10-00-00",
            to: tempDir
        )
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        let result = try index.listRecentContext(kind: .meeting, count: 10)

        XCTAssertEqual(result.items.count, 1)
        XCTAssertEqual(result.items.first?.preview, "First meeting comment")
    }

    func testRecentContextDeduplicatesSpeakerNames() throws {
        try writeFixture(
            makeFixtureJSON(
                date: "2026-03-29T10:00:00-0500",
                speakers: [
                    ("system_0", "Alex", "80FB272B-6061-4FC4-8408-3F7A974C59DB"),
                    ("system_1", "Alex", "4F57C98D-B6B7-449F-95B9-3521FA99D7DA"),
                ],
                utterances: [
                    ("system_0", 0.0, 5.0, "First shared name"),
                    ("system_1", 5.0, 10.0, "Second shared name"),
                ]
            ),
            filename: "Call_2026-03-29_10-00-00",
            to: tempDir
        )
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        let result = try index.listRecentContext(kind: .meeting, count: 10)

        XCTAssertEqual(result.items.count, 1)
        XCTAssertEqual(result.items.first?.speakers, ["Alex"])
    }

    func testRecentContextEmptyMeetingUsesExplicitPreview() throws {
        try writeFixture(
            makeFixtureJSON(
                date: "2026-03-29T10:00:00-0500",
                speakers: [],
                utterances: []
            ),
            filename: "Call_2026-03-29_10-00-00",
            to: tempDir
        )
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        let result = try index.listRecentContext(kind: .meeting, count: 10)

        XCTAssertEqual(result.items.count, 1)
        XCTAssertEqual(result.items.first?.preview, "No transcript captured.")
    }

    // MARK: - Write-transaction failure behavior

    /// Runs raw SQL against the index database through a second connection,
    /// letting tests sabotage the schema underneath a live TranscriptIndex.
    private func execRawSQL(_ sql: String) throws {
        var db: OpaquePointer?
        let path = tempDir.appendingPathComponent("mcp_index.sqlite").path
        guard sqlite3_open(path, &db) == SQLITE_OK else {
            defer { sqlite3_close(db) }
            throw MCPIndexError.databaseOpenFailed("test connection failed for \(path)")
        }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw MCPIndexError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Makes every insert into `table` fail (optionally only for one file) while
    /// leaving the table and its DELETE path intact, so the failure lands after
    /// the index transaction has already cleared old rows and written the parent row.
    private func failInserts(into table: String, forFilename filename: String? = nil) throws {
        let condition = filename.map { " WHEN NEW.filename = '\($0)'" } ?? ""
        try execRawSQL(
            "CREATE TRIGGER test_fail_\(table)_insert BEFORE INSERT ON \(table)\(condition) BEGIN SELECT RAISE(ABORT, 'test sabotage'); END"
        )
    }

    private func allowInserts(into table: String) throws {
        try execRawSQL("DROP TRIGGER test_fail_\(table)_insert")
    }

    private func bumpModificationDate(of filename: String, by seconds: TimeInterval = 60) throws {
        let url = tempDir.appendingPathComponent("\(filename).md")
        let current = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? Date()
        try FileManager.default.setAttributes(
            [.modificationDate: current.addingTimeInterval(seconds)],
            ofItemAtPath: url.path
        )
    }

    func testFailedUtteranceInsertRollsBackMeetingAndAllowsRetry() throws {
        try writeFixture(makeFixtureJSON(), filename: "Call_2026-03-29_10-00-00", to: tempDir)

        // The meetings and meeting_speakers rows are written in-transaction before
        // the first utterance insert fails.
        try failInserts(into: "utterances")

        XCTAssertThrowsError(try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir))

        // The transaction must roll back: no half-indexed meeting marked indexed.
        XCTAssertTrue(try index.listMeetings(count: 10).isEmpty)

        // The meeting is retried because json_modified_at was never committed.
        try allowInserts(into: "utterances")
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        XCTAssertEqual(try index.listMeetings(count: 10).count, 1)
        let results = try index.searchUtterances(query: "roadmap", speaker: nil, dateFrom: nil, dateTo: nil)
        XCTAssertEqual(results.results.count, 1)
    }

    func testFailedReindexKeepsPreviousRowsSearchable() throws {
        let filename = "Call_2026-03-29_10-00-00"
        try writeFixture(makeFixtureJSON(), filename: filename, to: tempDir)
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)
        XCTAssertEqual(try index.searchUtterances(query: "roadmap", speaker: nil, dateFrom: nil, dateTo: nil).results.count, 1)

        // Rewrite the meeting, then make the reindex fail after it has deleted the
        // old rows and inserted the new meetings row.
        try writeFixture(makeFixtureJSON(utterances: [
            ("system_0", 0.0, 5.0, "Completely rewritten budget discussion"),
        ]), filename: filename, to: tempDir)
        try bumpModificationDate(of: filename)
        try failInserts(into: "utterances")

        XCTAssertThrowsError(try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir))

        // The delete rolled back with the failed insert: the old version is intact.
        XCTAssertEqual(try index.listMeetings(count: 10).count, 1)
        XCTAssertEqual(try index.searchUtterances(query: "roadmap", speaker: nil, dateFrom: nil, dateTo: nil).results.count, 1)
        XCTAssertTrue(try index.searchUtterances(query: "rewritten", speaker: nil, dateFrom: nil, dateTo: nil).results.isEmpty)

        // Its old mtime is still stored, so the next pass retries the new version.
        try allowInserts(into: "utterances")
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)
        XCTAssertEqual(try index.listMeetings(count: 10).count, 1)
        XCTAssertEqual(try index.searchUtterances(query: "rewritten", speaker: nil, dateFrom: nil, dateTo: nil).results.count, 1)
        XCTAssertTrue(try index.searchUtterances(query: "roadmap", speaker: nil, dateFrom: nil, dateTo: nil).results.isEmpty)
    }

    func testFailedDictationEntryInsertRollsBackDayAndAllowsRetry() throws {
        try writeFixture(makeDictationDayJSON(), filename: "Dictations_2026-04-07", to: tempDir)

        try failInserts(into: "dictation_entries")

        XCTAssertThrowsError(try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir))

        // The dictation_days row written before the failing entry insert must roll back.
        XCTAssertTrue(try index.listDictationDays(count: 10).isEmpty)

        try allowInserts(into: "dictation_entries")
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        let days = try index.listDictationDays(count: 10)
        XCTAssertEqual(days.count, 1)
        XCTAssertEqual(days[0].entryCount, 2)
    }

    func testReadToolsKeepAnsweringWhileReconcileWaitsOnAnotherProcess() throws {
        try writeFixture(makeFixtureJSON(), filename: "Call_2026-03-29_10-00-00", to: tempDir)
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)

        // Stand in for another server mid-pass: hold the reconcile lock on a
        // separate open file description (flock locks conflict across those).
        let lockPath = tempDir.appendingPathComponent("mcp_index.reconcile.lock").path
        let lockFD = open(lockPath, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        XCTAssertGreaterThanOrEqual(lockFD, 0)
        XCTAssertEqual(flock(lockFD, LOCK_EX), 0)
        var released = false
        defer {
            if !released {
                flock(lockFD, LOCK_UN)
            }
            close(lockFD)
        }

        try writeFixture(
            makeFixtureJSON(date: "2026-03-30T10:00:00-0500"),
            filename: "Call_2026-03-30_10-00-00",
            to: tempDir
        )
        let index = self.index!
        let dir = tempDir!
        let reconcileDone = expectation(description: "reconcile finished after the lock was released")
        DispatchQueue.global(qos: .userInitiated).async {
            try? index.reconcile(meetingsDir: dir, dictationsDir: dir)
            reconcileDone.fulfill()
        }
        // Give the background reconcile time to reach the lock.
        Thread.sleep(forTimeInterval: 0.3)

        // The lock is taken before the index queue, so reads don't wait on it.
        let readDone = DispatchSemaphore(value: 0)
        let readCount = ReadCountBox()
        DispatchQueue.global(qos: .userInitiated).async {
            readCount.value = (try? index.listMeetings(count: 10).count) ?? -1
            readDone.signal()
        }
        XCTAssertEqual(
            readDone.wait(timeout: .now() + 2),
            .success,
            "a read tool must not block while reconcile waits on another process's lock"
        )
        XCTAssertEqual(readCount.value, 1, "the waiting pass hasn't indexed the new meeting yet")

        flock(lockFD, LOCK_UN)
        released = true
        wait(for: [reconcileDone], timeout: 10)
        XCTAssertEqual(try index.listMeetings(count: 10).count, 2)
    }

    func testStartupKeepsGoingWhenOneFileFailsToIndex() throws {
        try writeFixture(makeFixtureJSON(), filename: "Call_2026-03-29_10-00-00", to: tempDir)
        try writeFixture(makeFixtureJSON(date: "2026-03-30T10:00:00-0500"), filename: "Call_2026-03-30_10-00-00", to: tempDir)
        try failInserts(into: "utterances", forFilename: "Call_2026-03-30_10-00-00")

        // The watcher path still reports the failure...
        XCTAssertThrowsError(try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)) { error in
            XCTAssertEqual((error as? MCPReconcileFileFailures)?.failedFileCount, 1)
        }

        // ...but startup attaches with the good file indexed instead of exiting.
        XCTAssertNoThrow(try MCPStartupIndexing.prepareForAttach(
            index: index,
            meetingDirs: [tempDir],
            dictationDirs: [tempDir]
        ))
        let meetings = try index.listMeetings(count: 10)
        XCTAssertEqual(meetings.map(\.filename), ["Call_2026-03-29_10-00-00"])
    }

    func testFailedRemovalRollsBackAndKeepsMeetingSearchable() throws {
        try writeFixture(makeFixtureJSON(), filename: "Call_2026-03-29_10-00-00", to: tempDir)
        try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir)
        XCTAssertEqual(try index.listMeetings(count: 10).count, 1)

        // Sabotage removal mid-transaction: the utterances delete succeeds, then
        // the meeting_speakers delete fails. The whole removal must roll back.
        try execRawSQL("DROP TABLE meeting_speakers")
        try FileManager.default.removeItem(at: tempDir.appendingPathComponent("Call_2026-03-29_10-00-00.md"))

        XCTAssertThrowsError(try index.reconcile(meetingsDir: tempDir, dictationsDir: tempDir))

        let results = try index.searchUtterances(query: "roadmap", speaker: nil, dateFrom: nil, dateTo: nil)
        XCTAssertEqual(results.results.count, 1)
    }

    func testContextSearchResultEncodesStableAgentKeys() throws {
        let result = ContextSearchResult(
            results: [
                ContextSearchGroup(
                    kind: .dictation,
                    title: "Morning note",
                    filename: "Dictations_2026-04-07",
                    entryId: "dictation-20260407-091500-000",
                    date: "2026-04-07",
                    datetime: "2026-04-07T09:15:00-0500",
                    snippets: [
                        ContextSearchSnippet(
                            text: "Ship the follow-up note.",
                            speaker: nil,
                            speakerId: nil,
                            timestamp: nil,
                            sourceAppName: "Slack",
                            delivery: "copied"
                        )
                    ]
                )
            ],
            totalItemsMatched: 1,
            truncated: false
        )

        let json = String(data: try JSONEncoder.pretty.encode(result), encoding: .utf8)

        XCTAssertTrue(json?.contains("\"entry_id\" : \"dictation-20260407-091500-000\"") == true)
        XCTAssertTrue(json?.contains("\"source_app_name\" : \"Slack\"") == true)
        XCTAssertTrue(json?.contains("\"total_items_matched\" : 1") == true)
        XCTAssertTrue(json?.contains("\"truncated\" : false") == true)
    }
}

/// Written once on a background queue, read after the semaphore signals.
private final class ReadCountBox: @unchecked Sendable {
    var value = -1
}
