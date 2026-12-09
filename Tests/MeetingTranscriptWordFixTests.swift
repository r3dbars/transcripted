import Foundation

func testMeetingTranscriptWordFix() {
    runSuite("Fixing a clicked word changes only that spot in the saved meeting") {
        let markdown = wordFixMeeting()
        let lines = HomeMeetingPreviewContent.make(from: markdown).transcriptLines
        // Line 1 says "zefirin" twice; fix the second one only.
        let spot = wordFixSpot(lines: lines, lineIndex: 1, word: "zefirin", occurrence: 1)

        guard case .success(let fixed) = MeetingTranscriptWordFix.replacing(spot, with: "Zephyrine", in: markdown) else {
            assertTrue(false, "the clicked word should be found")
            return
        }
        assertTrue(fixed.contains("Ask zefirin to send the zefirin notes.") == false, "the clicked line changed")
        assertTrue(fixed.contains("Ask zefirin to send the Zephyrine notes."), "only the clicked occurrence changes, not the first one on the line")
        assertTrue(fixed.contains("We tried zefirin last week."), "the same word on another line stays")
        assertTrue(fixed.contains("- follow up with zefirin"), "notes after the transcript stay the user's")
        assertTrue(fixed.contains("title: \"Zefirin sync\""), "frontmatter stays")
        assertTrue(fixed.contains("**00:07**  [System/Dana]"), "timestamps and speaker labels stay")
        assertEqual(
            fixed.components(separatedBy: "\n").count,
            markdown.components(separatedBy: "\n").count,
            "a fix never adds or removes lines"
        )
        let after = HomeMeetingPreviewContent.make(from: fixed).transcriptLines
        assertEqual(after.map(\.time), lines.map(\.time), "the shown lines keep their times, so click-to-play still lands on the same line")
    }

    runSuite("Fixing a clicked word works on continuation lines and v2 rows") {
        let styled = wordFixMeeting()
        let styledLines = HomeMeetingPreviewContent.make(from: styled).transcriptLines
        let spot = wordFixSpot(lines: styledLines, lineIndex: 2, word: "zefirin", occurrence: 1)
        guard case .success(let fixed) = MeetingTranscriptWordFix.replacing(spot, with: "Zephyrine", in: styled) else {
            assertTrue(false, "a word on a wrapped continuation line should be found")
            return
        }
        assertTrue(fixed.contains("and Zephyrine again on the next line."), "the second file line of a turn is fixed")

        let v2 = """
        ---
        capture_type: meeting
        format_version: 2
        ---

        ## Transcript

        [00:00] **You:** Morning, the kestral build is green.

        [00:04] **Speaker 1:** Great, ship kestral today.
        """
        let v2Lines = HomeMeetingPreviewContent.make(from: v2).transcriptLines
        let v2Spot = wordFixSpot(lines: v2Lines, lineIndex: 1, word: "kestral", occurrence: 0)
        guard case .success(let v2Fixed) = MeetingTranscriptWordFix.replacing(v2Spot, with: "Kestrel", in: v2) else {
            assertTrue(false, "a v2 row's word should be found")
            return
        }
        assertTrue(v2Fixed.contains("[00:04] **Speaker 1:** Great, ship Kestrel today."), "the v2 row is fixed after its label")
        assertTrue(v2Fixed.contains("the kestral build is green"), "the other row stays")
    }

    runSuite("Fixing a clicked word refuses when the screen no longer matches the file") {
        let markdown = wordFixMeeting()
        let lines = HomeMeetingPreviewContent.make(from: markdown).transcriptLines
        let real = wordFixSpot(lines: lines, lineIndex: 1, word: "zefirin", occurrence: 0)

        let stale = MeetingWordFixSpot(lineIndex: 1, lineText: "Something else was said.", wordRange: real.wordRange)
        assertEqual(MeetingTranscriptWordFix.replacing(stale, with: "Zephyrine", in: markdown), .failure(.lineChanged), "a line that changed since it was shown is never guessed at")

        let outOfRange = MeetingWordFixSpot(lineIndex: 40, lineText: real.lineText, wordRange: real.wordRange)
        assertEqual(MeetingTranscriptWordFix.replacing(outOfRange, with: "Zephyrine", in: markdown), .failure(.lineChanged), "a line that's gone is refused")

        let midWord = MeetingWordFixSpot(lineIndex: 1, lineText: real.lineText, wordRange: NSRange(location: real.wordRange.location + 1, length: 3))
        assertEqual(MeetingTranscriptWordFix.replacing(midWord, with: "x", in: markdown), .failure(.spotNotFound), "part of a word is not a word")

        // A quote line is shown as part of the turn but isn't spoken text the
        // file walk fixes, so the screen and the file disagree before the spot.
        let mismatched = markdown.replacingOccurrences(
            of: "We tried zefirin last week.",
            with: "We tried zefirin last week.\n> zefirin quote"
        )
        let mismatchedLines = HomeMeetingPreviewContent.make(from: mismatched).transcriptLines
        let ambiguous = wordFixSpot(lines: mismatchedLines, lineIndex: 1, word: "zefirin", occurrence: 1)
        assertEqual(
            MeetingTranscriptWordFix.replacing(ambiguous, with: "Zephyrine", in: mismatched),
            .failure(.spotNotFound),
            "when the screen and the file read differently before the spot, nothing is written"
        )
    }

    runSuite("Fixing a clicked word needs a real, one-line replacement") {
        let markdown = wordFixMeeting()
        let lines = HomeMeetingPreviewContent.make(from: markdown).transcriptLines
        let spot = wordFixSpot(lines: lines, lineIndex: 1, word: "zefirin", occurrence: 0)
        assertEqual(MeetingTranscriptWordFix.replacing(spot, with: "   ", in: markdown), .failure(.invalidReplacement), "an empty fix is refused")
        assertEqual(MeetingTranscriptWordFix.replacing(spot, with: "zefirin", in: markdown), .failure(.invalidReplacement), "the same word is not a fix")
        guard case .success(let fixed) = MeetingTranscriptWordFix.replacing(spot, with: " Zephyrine\nLabs ", in: markdown) else {
            assertTrue(false, "a multi-word fix should apply")
            return
        }
        assertTrue(fixed.contains("Ask Zephyrine Labs to send"), "a pasted line break becomes a space and never splits the line")
    }

    runSuite("Clickable words keep inner apostrophes and hyphens") {
        let text = "Don't e-mail zefirin, okay?"
        let words = MeetingTranscriptWordFix.wordRanges(in: text).map { (text as NSString).substring(with: $0) }
        assertEqual(words, ["Don't", "e-mail", "zefirin", "okay"], "edge punctuation is not part of a word")
    }

    runSuite("Fixing a clicked word saves a backup that Undo puts back") {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent("build/meeting-word-fix-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        do {
            let meetings = root.appendingPathComponent("meetings", isDirectory: true)
            try fm.createDirectory(at: meetings, withIntermediateDirectories: true)
            let backups = DictionaryPastMeetingBackupStore(root: root.appendingPathComponent("backups", isDirectory: true))
            let url = meetings.appendingPathComponent("2026-12-01 Zefirin sync.md")
            let original = wordFixMeeting()
            try original.write(to: url, atomically: true, encoding: .utf8)
            let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
            try fm.setAttributes([.creationDate: createdAt], ofItemAtPath: url.path)

            let lines = HomeMeetingPreviewContent.make(from: original).transcriptLines
            let spot = wordFixSpot(lines: lines, lineIndex: 0, word: "zefirin", occurrence: 0)
            guard case .success(let receipt) = MeetingTranscriptWordFix.apply(spot, replacement: "Zephyrine", meetingAt: url, backups: backups) else {
                assertTrue(false, "the fix should be written")
                return
            }
            let saved = try String(contentsOf: url, encoding: .utf8)
            assertTrue(saved.contains("We tried Zephyrine last week."), "the meeting file has the fix")
            assertTrue(saved.contains("Ask zefirin to send the zefirin notes."), "other spots stay")
            assertEqual(receipt.entry, CustomDictionaryEntry(spoken: "zefirin", replacement: "Zephyrine"), "the receipt names the word and its fix")
            assertEqual(receipt.fixedCount, 1, "one meeting changed")
            assertEqual(try fm.attributesOfItem(atPath: url.path)[.creationDate] as? Date, createdAt, "the meeting keeps its place in the list")
            assertEqual(backups.recentReceipts(meetingsDirectory: meetings).map(\.id), [receipt.id], "Undo survives a relaunch")

            let undo = DictionaryPastMeetingFix.undo(receipt, meetingsDirectory: meetings, backups: backups)
            assertEqual(undo.restoredURLs.map(\.lastPathComponent), [url.lastPathComponent], "Undo restores the meeting")
            assertEqual(try String(contentsOf: url, encoding: .utf8), original, "Undo puts back the exact original")

            let staleSpot = MeetingWordFixSpot(lineIndex: 0, lineText: "Not what the file says.", wordRange: spot.wordRange)
            assertEqual(
                MeetingTranscriptWordFix.apply(staleSpot, replacement: "Zephyrine", meetingAt: url, backups: backups),
                .failure(.lineChanged),
                "a refused fix writes nothing"
            )
            assertEqual(try String(contentsOf: url, encoding: .utf8), original, "the file is untouched after a refusal")
            assertTrue(backups.recentReceipts(meetingsDirectory: meetings).isEmpty, "a refused fix leaves no Undo behind")

            let missing = meetings.appendingPathComponent("gone.md")
            assertEqual(
                MeetingTranscriptWordFix.apply(spot, replacement: "Zephyrine", meetingAt: missing, backups: backups),
                .failure(.couldNotWrite),
                "a meeting that's gone is reported, not created"
            )
            assertFalse(fm.fileExists(atPath: missing.path), "nothing is written for a missing meeting")
        } catch {
            assertTrue(false, "word fix fixture failed: \(error)")
        }
    }

    runSuite("Adding a clicked word to Corrections never overwrites a different fix") {
        var stored = "zefirin -> Zephyrine\nKestrel"
        let commit: ((String) throws -> String?) throws -> String = { change in
            if let next = try change(stored) { stored = next }
            return stored
        }
        assertEqual(
            CustomDictionaryApproval.add([CustomDictionaryEntry(spoken: "orbitly", replacement: "Orbitlee")], commit: commit),
            .saved(added: 1, conflicts: 0),
            "a new word is added"
        )
        assertTrue(stored.hasSuffix("orbitly -> Orbitlee"), "it is appended as heard -> right")
        assertEqual(
            CustomDictionaryApproval.add([CustomDictionaryEntry(spoken: "Zefirin", replacement: "Zefir")], commit: commit),
            .saved(added: 0, conflicts: 1),
            "a word with a different saved fix is left alone"
        )
        assertTrue(stored.contains("zefirin -> Zephyrine"), "the saved fix stays")
        assertEqual(
            CustomDictionaryApproval.add([CustomDictionaryEntry(spoken: "zefirin", replacement: "Zephyrine")], commit: commit),
            .saved(added: 0, conflicts: 0),
            "the same fix again adds nothing"
        )
        assertEqual(
            MeetingWordFixCopy.correctionsNote(.saved(added: 0, conflicts: 1), entry: CustomDictionaryEntry(spoken: "Zefirin", replacement: "Zefir")),
            "\u{201C}Zefirin\u{201D} already has a different fix in Corrections, so that stays.",
            "the popover says why nothing was added"
        )
    }

    runSuite("Undo of a clicked-word fix only removes the rule it added") {
        let added = CustomDictionaryEntry(spoken: "orbitly", replacement: "Orbitlee")
        let raw = "zefirin -> Zephyrine\norbitly -> Orbitlee\nKestrel"
        assertEqual(
            MeetingTranscriptWordFix.removingAddedCorrection(added, from: raw),
            "zefirin -> Zephyrine\nKestrel",
            "the added line goes, every other line stays byte for byte"
        )
        assertNil(
            MeetingTranscriptWordFix.removingAddedCorrection(added, from: "zefirin -> Zephyrine\norbitly -> Orbit Lee"),
            "a rule the user edited since is not theirs to lose"
        )
    }
}

private func wordFixSpot(lines: [HomeMeetingTranscriptLine], lineIndex: Int, word: String, occurrence: Int) -> MeetingWordFixSpot {
    let text = lines[lineIndex].text
    let ranges = MeetingTranscriptWordFix.wordRanges(in: text).filter {
        (text as NSString).substring(with: $0) == word
    }
    return MeetingWordFixSpot(lineIndex: lineIndex, lineText: text, wordRange: ranges[occurrence])
}

private func wordFixMeeting() -> String {
    """
    ---
    title: "Zefirin sync"
    capture_id: "6A1B0000-0000-0000-0000-0000000000E3"
    capture_type: meeting
    ---

    # Zefirin sync

    Recorded Dec 1, 2026 at 9:00 AM  •  1 min  •  30 words  •  3 turns

    ## Transcript

    **00:00**  [Mic/You]
    We tried zefirin last week.

    **00:07**  [System/Dana]
    Ask zefirin to send the zefirin notes.

    **00:15**  [Mic/You]
    Sure, I will ping zefirin today
    and zefirin again on the next line.

    ---

    ## Notes

    - follow up with zefirin
    """
}
