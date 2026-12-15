import Foundation

func testMisheardWordFix() {
    runSuite("MisheardWordFix offers a few selected words as one heard phrase") {
        let line = "We track it in post hog, mostly."
        let phrase = (line as NSString).range(of: "post hog,")
        let selection = MisheardWordFix.heardSelection(inLine: line, selectedRange: phrase)
        assertEqual(selection?.word, "post hog", "a few words on one line are one heard phrase, edge punctuation trimmed")
        assertEqual(selection?.range, (line as NSString).range(of: "post hog"), "the range points at the words, not the comma")

        let partial = NSRange(location: phrase.location, length: 6)
        assertNil(MisheardWordFix.heardSelection(inLine: line, selectedRange: partial), "a drag that stops inside a word offers nothing")
        let twoLines = "post hog\nmostly"
        assertNil(
            MisheardWordFix.heardSelection(inLine: twoLines, selectedRange: NSRange(location: 0, length: 15)),
            "a selection across lines offers nothing"
        )
    }

    runSuite("MisheardWordFix suggests close spellings from Corrections and saved people") {
        let corrections = [
            CustomDictionaryEntry(spoken: "post hog", replacement: "PostHog"),
            CustomDictionaryEntry(spoken: "Kubernetes", replacement: "Kubernetes"),
            CustomDictionaryEntry(spoken: "jera", replacement: "Jira"),
        ]
        let names = ["Priya Raman", "Claude"]

        assertEqual(
            MisheardWordFix.suggestions(heard: "posthog", corrections: corrections, names: names).first,
            "PostHog",
            "a rule's right spelling comes first when its heard side matches, spaces and case aside"
        )
        assertEqual(
            MisheardWordFix.suggestions(heard: "Cloud", corrections: corrections, names: names),
            ["Claude"],
            "a saved person's name that looks like the heard word is offered; unrelated ones are not"
        )
        assertEqual(
            MisheardWordFix.suggestions(heard: "Kubernetis", corrections: corrections, names: names).first,
            "Kubernetes",
            "bare Corrections terms are offered too"
        )
        assertEqual(
            MisheardWordFix.suggestions(heard: "zzqx", typed: "Pri", corrections: corrections, names: names),
            ["Priya Raman"],
            "what's typed so far finds a spelling that starts with it"
        )
        assertTrue(
            MisheardWordFix.suggestions(heard: "Jira", corrections: corrections, names: names).allSatisfy { $0 != "Jira" },
            "the heard words themselves are never offered, since picking them changes nothing"
        )
        assertTrue(
            MisheardWordFix.suggestions(heard: "posthog", typed: "PostHog", corrections: corrections).allSatisfy { $0 != "PostHog" },
            "the spelling already in the field isn't offered again"
        )
        assertEqual(
            MisheardWordFix.suggestions(heard: "abcd", corrections: (0..<10).map {
                CustomDictionaryEntry(spoken: "abc\($0)", replacement: "Abc\($0)")
            }).count,
            3,
            "at most three suggestions"
        )
    }

    runSuite("MisheardWordFix one-spot fix changes only the selected spot") {
        let markdown = misheardMeeting("""
        **00:00**  [Mic/You]
        I asked cloud about it. Cloud said yes.

        **00:09**  [System/Speaker 2]
        Cloud is up.

        **00:14**  [Mic/You]
        Cloud is up.

        [00:20] [System/Speaker 2] Check cloud.example.com and `cloud` later, cloud.
        """)
        let rows = HomeMeetingPreviewContent.make(from: markdown).transcriptLines
        assertEqual(rows.count, 4, "fixture rows parse")
        let fix = CustomDictionaryEntry(spoken: "cloud", replacement: "Claude")

        let first = rows[0].text
        let second = spot(row: 0, rows: rows, occurrence: 0, of: "Cloud")
        let result = DictionaryPastMeetingFix.replacingOneSpot(fix, at: second, in: markdown)
        assertTrue(result?.contains("I asked cloud about it. Claude said yes.") == true, "only the selected occurrence on the row changes: \(first)")
        assertEqual(result?.components(separatedBy: "Cloud is up.").count, 3, "other rows that say it stay as they were")

        let duplicate = DictionaryPastMeetingFix.replacingOneSpot(fix, at: spot(row: 2, rows: rows, occurrence: 0, of: "Cloud"), in: markdown)
        assertTrue(
            duplicate?.contains("[System/Speaker 2]\nCloud is up.\n\n**00:14**  [Mic/You]\nClaude is up.") == true,
            "with two identical rows, the one selected changes, not the first"
        )

        let last = spot(row: 3, rows: rows, occurrence: 2, of: "cloud")
        assertTrue(
            DictionaryPastMeetingFix.replacingOneSpot(fix, at: last, in: markdown)?
                .contains("Check cloud.example.com and `cloud` later, Claude.") == true,
            "a raw-format row fixes its spot and leaves links and code around it alone"
        )
        assertNil(
            DictionaryPastMeetingFix.replacingOneSpot(fix, at: spot(row: 3, rows: rows, occurrence: 1, of: "cloud"), in: markdown),
            "words inside code are refused, not fixed"
        )

        let stale = MisheardWordSpot(lineIndex: 1, lineTime: rows[1].time, lineText: "Cloud is down.", range: NSRange(location: 0, length: 5))
        assertNil(DictionaryPastMeetingFix.replacingOneSpot(fix, at: stale, in: markdown), "a row whose text changed since it was shown is refused")
        let notWhole = MisheardWordSpot(lineIndex: 1, lineTime: rows[1].time, lineText: rows[1].text, range: NSRange(location: 1, length: 4))
        assertNil(DictionaryPastMeetingFix.replacingOneSpot(fix, at: notWhole, in: markdown), "a range that isn't a whole match is refused")

        // A quoted line the shown rows fold in but the fix never touches:
        // rows after it no longer line up, so they're refused, not guessed.
        let quoted = misheardMeeting("""
        **00:00**  [Mic/You]
        > cloud
        Cloud is up.

        **00:05**  [Mic/You]
        Cloud is up.
        """)
        let quotedRows = HomeMeetingPreviewContent.make(from: quoted).transcriptLines
        assertNil(
            DictionaryPastMeetingFix.replacingOneSpot(fix, at: spot(row: 1, rows: quotedRows, occurrence: 0, of: "Cloud"), in: quoted),
            "a row after one that doesn't line up with the file is refused"
        )

        let wrapped = misheardMeeting("**00:00**  [Mic/You]\nWe moved to cloud\nand cloud stayed.")
        let wrappedRows = HomeMeetingPreviewContent.make(from: wrapped).transcriptLines
        assertTrue(
            DictionaryPastMeetingFix.replacingOneSpot(fix, at: spot(row: 0, rows: wrappedRows, occurrence: 1, of: "cloud"), in: wrapped)?
                .contains("We moved to cloud\nand Claude stayed.") == true,
            "a row written over two lines fixes the spot on the right line and keeps the line break"
        )

        let preamble = misheardMeeting("Cloud is up.\n\n**00:00**  [Mic/You]\nCloud is up.")
        let preambleRows = HomeMeetingPreviewContent.make(from: preamble).transcriptLines
        assertEqual(
            DictionaryPastMeetingFix.replacingOneSpot(fix, at: spot(row: 0, rows: preambleRows, occurrence: 0, of: "Cloud"), in: preamble),
            misheardMeeting("Cloud is up.\n\n**00:00**  [Mic/You]\nClaude is up."),
            "text before the first turn isn't a row, so the row's own words change"
        )

        let coded = misheardMeeting("[00:01] [Mic/You] We use `cloud` today.")
        let codedRows = HomeMeetingPreviewContent.make(from: coded).transcriptLines
        let acrossCode = CustomDictionaryEntry(spoken: "use `cloud` today", replacement: "use Claude today")
        assertNil(
            DictionaryPastMeetingFix.replacingOneSpot(acrossCode, at: spot(row: 0, rows: codedRows, occurrence: 0, of: "use `cloud` today"), in: coded),
            "a selection that crosses code is refused"
        )

        let repeated = misheardMeeting("[00:01] [Mic/You] It was very very very good.")
        let repeatedRows = HomeMeetingPreviewContent.make(from: repeated).transcriptLines
        let lastTwoStart = (repeatedRows[0].text as NSString).range(of: "very very good").location
        let lastTwo = MisheardWordSpot(lineIndex: 0, lineTime: repeatedRows[0].time, lineText: repeatedRows[0].text, range: NSRange(location: lastTwoStart, length: 9))
        assertEqual(
            DictionaryPastMeetingFix.replacingOneSpot(CustomDictionaryEntry(spoken: "very very", replacement: "really"), at: lastTwo, in: repeated),
            misheardMeeting("[00:01] [Mic/You] It was very really good."),
            "overlapping repeats fix the words actually selected"
        )

        let movedTurn = MisheardWordSpot(lineIndex: 1, lineTime: "00:10", lineText: rows[1].text, range: NSRange(location: 0, length: 5))
        assertNil(DictionaryPastMeetingFix.replacingOneSpot(fix, at: movedTurn, in: markdown), "a row whose time changed since it was shown is refused")

        let linked = misheardMeeting("[00:01] [Mic/You] See [cloud service](https://example.com) and [[Cloud]] now.")
        let linkedRows = HomeMeetingPreviewContent.make(from: linked).transcriptLines
        assertNil(
            DictionaryPastMeetingFix.replacingOneSpot(fix, at: spot(row: 0, rows: linkedRows, occurrence: 0, of: "cloud"), in: linked),
            "a Markdown link's label is refused"
        )
        assertNil(
            DictionaryPastMeetingFix.replacingOneSpot(fix, at: spot(row: 0, rows: linkedRows, occurrence: 0, of: "Cloud"), in: linked),
            "a wiki link is refused"
        )

        let fenced = misheardMeeting("[00:01] [Mic/You] Run this:\n```\ncloud deploy\n```")
        let fencedRows = HomeMeetingPreviewContent.make(from: fenced).transcriptLines
        assertNil(
            DictionaryPastMeetingFix.replacingOneSpot(fix, at: spot(row: 0, rows: fencedRows, occurrence: 0, of: "cloud"), in: fenced),
            "a turn holding fenced code is refused"
        )

        let doubleTick = misheardMeeting("[00:01] [Mic/You] Type ``x cloud y`` now.")
        let doubleTickRows = HomeMeetingPreviewContent.make(from: doubleTick).transcriptLines
        assertNil(
            DictionaryPastMeetingFix.replacingOneSpot(fix, at: spot(row: 0, rows: doubleTickRows, occurrence: 0, of: "cloud"), in: doubleTick),
            "a double-backtick code span is refused"
        )

        let structural = CustomDictionaryEntry(spoken: "cloud", replacement: "# Cloud")
        assertNil(
            DictionaryPastMeetingFix.replacingOneSpot(structural, at: spot(row: 1, rows: rows, occurrence: 0, of: "Cloud"), in: markdown),
            "a fix that would turn a spoken line into a heading is refused"
        )

        let phrase = CustomDictionaryEntry(spoken: "cloud said", replacement: "Claude said")
        let phraseSpot = spot(row: 0, rows: rows, occurrence: 0, of: "Cloud said")
        assertTrue(
            DictionaryPastMeetingFix.replacingOneSpot(phrase, at: phraseSpot, in: markdown)?
                .contains("I asked cloud about it. Claude said yes.") == true,
            "a few words fix as one spot"
        )
    }

    runSuite("MisheardWordFix one-spot fix is backed up and Undo restores it") {
        withMisheardMeetingsDirectory { root, meetings, backups in
            let url = meetings.appendingPathComponent("2026-12-01 Sync.md")
            let other = meetings.appendingPathComponent("2026-12-02 Standup.md")
            let original = misheardMeeting("**00:00**  [Mic/You]\nAsk in the team, in the end.")
            let otherOriginal = misheardMeeting("**00:00**  [Mic/You]\nin the")
            try original.write(to: url, atomically: true, encoding: .utf8)
            try otherOriginal.write(to: other, atomically: true, encoding: .utf8)
            let rows = HomeMeetingPreviewContent.make(from: original).transcriptLines

            // Common words: a rule is refused, but one spot is fine.
            assertEqual(MisheardWordFix.plan(heard: "in the", correct: "Inthe"), .failure(.commonWords), "too common for a rule")
            guard case .success(let fix) = MisheardWordFix.spotFix(heard: "in the", correct: "Inthe") else {
                assertTrue(false, "one spot takes common words")
                return
            }
            assertEqual(MisheardWordFix.spotFix(heard: "in the", correct: "in the"), .failure(.unchanged), "the same text changes nothing")

            let target = spot(row: 0, rows: rows, occurrence: 0, of: "in the")
            assertEqual(
                MisheardWordFix.fixSpot(fix, at: target, inMeetingAt: url, meetingsDirectory: meetings, backups: backups, expectedCaptureID: .some("SOMEONE-ELSE")),
                .notFound,
                "a different capture under the shown meeting's name is never written"
            )
            let outside = MisheardWordFix.fixSpot(
                fix, at: target, inMeetingAt: root.appendingPathComponent("elsewhere.md"),
                meetingsDirectory: meetings, backups: backups
            )
            assertEqual(outside, .notFound, "a file outside the meetings folder is never written")

            guard case .fixed(let receipt) = MisheardWordFix.fixSpot(
                fix, at: target, inMeetingAt: url, meetingsDirectory: meetings, backups: backups
            ) else {
                assertTrue(false, "the spot should be fixed")
                return
            }
            assertTrue(try String(contentsOf: url, encoding: .utf8).contains("Ask Inthe team, in the end."), "only the selected spot changed")
            assertEqual(try String(contentsOf: other, encoding: .utf8), otherOriginal, "other meetings are never touched")
            assertEqual(backups.recentReceipts(meetingsDirectory: meetings).map(\.id), [receipt.id], "the spot fix is kept for Undo after a relaunch")

            let undone = MisheardWordFix.undo([receipt], meetingsDirectory: meetings, backups: backups)
            assertEqual(undone.result.restoredURLs.map(\.lastPathComponent), [url.lastPathComponent], "Undo puts the meeting back")
            assertTrue(undone.remaining.isEmpty, "nothing left to undo")
            assertEqual(try String(contentsOf: url, encoding: .utf8), original, "Undo restores the file byte for byte")
            assertEqual(MisheardWordFixCopy.undone(undone.result, ruleSaved: false), "Put that spot back.", "the note doesn't mention a rule that was never saved")
        }
    }

    runSuite("MisheardWordFix Add to Corrections saves the rule, fixes this meeting, and offers the rest") {
        withMisheardMeetingsDirectory { _, meetings, backups in
            let current = meetings.appendingPathComponent("2026-12-03 Review.md")
            let past = meetings.appendingPathComponent("2026-12-01 Planning.md")
            try misheardMeeting("**00:00**  [Mic/You]\nOpen post hog. Post hog again.").write(to: current, atomically: true, encoding: .utf8)
            let pastOriginal = misheardMeeting("**00:00**  [Mic/You]\nWe added post hog.")
            try pastOriginal.write(to: past, atomically: true, encoding: .utf8)

            guard case .success(let plan) = MisheardWordFix.plan(heard: "post hog", correct: "PostHog") else {
                assertTrue(false, "a distinctive phrase makes a rule")
                return
            }
            var stored: [CustomDictionaryEntry] = []
            let outcome = MisheardWordFix.save(
                plan, fixingMeetingAt: current, meetingsDirectory: meetings, backups: backups,
                addRule: { rules in stored += rules; return .saved(added: rules.count, conflicts: 0) },
                storedRules: { stored }
            )
            assertEqual(stored, [plan.rule], "the rule goes to Corrections")
            guard case .saved(let receipt?, true) = outcome else {
                assertTrue(false, "the open meeting should be fixed: \(outcome)")
                return
            }
            assertTrue(try String(contentsOf: current, encoding: .utf8).contains("Open PostHog. PostHog again."), "every spot in this meeting changes")
            assertEqual(try String(contentsOf: past, encoding: .utf8), pastOriginal, "other meetings wait for the offer")

            let offer = MisheardWordFix.preview(plan, meetingsDirectory: meetings, storedRules: { stored })
            assertEqual(offer?.meetingURLs.map(\.lastPathComponent), [past.lastPathComponent], "the offer counts only meetings that still say it")

            // The offer fixes only the captures it counted.
            let counted = MisheardWordFix.captureIDs(of: offer?.meetingURLs ?? [])
            assertTrue(MisheardWordFix.isCountedCapture(past, raw: pastOriginal, counted: counted), "an unchanged meeting is still fixed")
            let replaced = pastOriginal.replacingOccurrences(of: "capture_type: meeting", with: "capture_type: meeting\ncapture_id: \"OTHER\"")
            assertFalse(MisheardWordFix.isCountedCapture(past, raw: replaced, counted: counted), "a different capture under the same name is left alone")
            assertFalse(MisheardWordFix.isCountedCapture(current, raw: pastOriginal, counted: counted), "a meeting that wasn't counted is left alone")
            try replaced.write(to: past, atomically: true, encoding: .utf8)
            let swapped = DictionaryPastMeetingFix.fix(
                plan.rewrite, allEntries: stored, meetingsAt: [past], backups: backups,
                isSameCapture: { url, raw in MisheardWordFix.isCountedCapture(url, raw: raw, counted: counted) }
            )
            assertEqual(swapped.fixedCount, 0, "a swapped capture is not written")
            assertEqual(swapped.skippedCount, 1, "a swapped capture is reported as skipped, not already fixed")
            try pastOriginal.write(to: past, atomically: true, encoding: .utf8)
            assertNil(
                MisheardWordFix.preview(plan, meetingsDirectory: meetings, excluding: past, storedRules: { stored }),
                "the open meeting is never offered as a past one"
            )

            let conflicted = MisheardWordFix.save(
                plan, fixingMeetingAt: current, meetingsDirectory: meetings, backups: backups,
                addRule: { _ in .saved(added: 0, conflicts: 1) }
            )
            assertEqual(conflicted, .differentSpellingExists, "a different saved fix is never overwritten")

            let undone = MisheardWordFix.undo([receipt], meetingsDirectory: meetings, backups: backups)
            assertEqual(undone.result.restoredURLs.count, 1, "Undo puts this meeting back")
        }
    }
}

/// The spot of the `occurrence`th (0-based) case-sensitive `words` in a row.
private func spot(row: Int, rows: [HomeMeetingTranscriptLine], occurrence: Int, of words: String) -> MisheardWordSpot {
    let text = rows[row].text as NSString
    var range = NSRange(location: NSNotFound, length: 0)
    var searchFrom = 0
    for _ in 0...occurrence {
        range = text.range(of: words, range: NSRange(location: searchFrom, length: text.length - searchFrom))
        searchFrom = NSMaxRange(range)
    }
    return MisheardWordSpot(lineIndex: row, lineTime: rows[row].time, lineText: rows[row].text, range: range)
}

private func misheardMeeting(_ transcript: String) -> String {
    "---\ncapture_type: meeting\n---\n\n# Sync\n\n## Transcript\n\n\(transcript)\n"
}

private func withMisheardMeetingsDirectory(_ body: (URL, URL, DictionaryPastMeetingBackupStore) throws -> Void) {
    let fm = FileManager.default
    let root = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
        .appendingPathComponent("build/misheard-word-fix-tests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let meetings = root.appendingPathComponent("meetings", isDirectory: true)
    do {
        try fm.createDirectory(at: meetings, withIntermediateDirectories: true)
        try body(root, meetings, DictionaryPastMeetingBackupStore(root: root.appendingPathComponent("backups", isDirectory: true)))
    } catch {
        assertTrue(false, "misheard word fix fixture failed: \(error)")
    }
    try? fm.removeItem(at: root)
}
