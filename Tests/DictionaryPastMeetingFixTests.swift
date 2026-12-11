import Foundation

func testDictionaryPastMeetingFix() {
    let cloud = CustomDictionaryEntry(spoken: "cloud", replacement: "Claude")

    runSuite("DictionaryPastMeetingFix only rewrites spoken transcript text") {
        let markdown = pastMeetingFixMarkdown()
        let result = DictionaryPastMeetingFix.replacing(cloud, in: markdown)

        assertEqual(result.count, 4, "every spoken cloud should be fixed, any case, like live transcription")
        assertTrue(result.markdown.contains("I asked Claude about it. Claude said yes."), "both matches on one line should change")
        assertTrue(result.markdown.contains("Cloudy weather, Claude storage."), "whole words only, matched without case like the live dictionary")
        assertTrue(result.markdown.contains("Then Claude's answer came back."), "a possessive still counts as the whole word")
        assertTrue(result.markdown.contains("title: \"Cloud sync review\""), "frontmatter must not change")
        assertTrue(result.markdown.contains("name: \"Cloud\""), "frontmatter speaker names must not change")
        assertTrue(result.markdown.contains("# Cloud sync review"), "the title heading must not change")
        assertTrue(result.markdown.contains("**00:12**  [System/Cloud]"), "speaker labels belong to the speaker editor")
        assertTrue(result.markdown.contains("## Notes\n\n- Move cloud storage to https://cloud.google.com/storage"), "sections after the transcript are the user's and must not change")
        assertTrue(result.markdown.contains("- Ask Cloud about pricing"), "the walk must stop at the next section heading")
        assertEqual(
            result.markdown.components(separatedBy: "\n").count,
            markdown.components(separatedBy: "\n").count,
            "a fix must never add or remove lines"
        )
    }

    runSuite("DictionaryPastMeetingFix scans, backs up, fixes, and undoes across meetings") {
        withTemporaryPastMeetingDirectory { root in
            let meetings = root.appendingPathComponent("meetings", isDirectory: true)
            try FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
            let backups = DictionaryPastMeetingBackupStore(root: root.appendingPathComponent("backups", isDirectory: true))

            let first = meetings.appendingPathComponent("2026-09-20 Cloud sync review.md")
            let second = meetings.appendingPathComponent("2026-09-21 Standup.md")
            let clean = meetings.appendingPathComponent("2026-09-22 Clean.md")
            let summary = meetings.appendingPathComponent("2026-09-20 Cloud sync review.summary.md")
            let agentFile = meetings.appendingPathComponent("CLAUDE.md")
            let firstOriginal = pastMeetingFixMarkdown()
            let secondOriginal = pastMeeting("**00:01**  [Mic/You]\nThe cloud build is green.")
            try firstOriginal.write(to: first, atomically: true, encoding: .utf8)
            try secondOriginal.write(to: second, atomically: true, encoding: .utf8)
            try pastMeeting("**00:01**  [Mic/You]\nNothing to fix.").write(to: clean, atomically: true, encoding: .utf8)
            try pastMeeting("cloud").write(to: summary, atomically: true, encoding: .utf8)
            try pastMeeting("cloud").write(to: agentFile, atomically: true, encoding: .utf8)
            try FileManager.default.createDirectory(at: meetings.appendingPathComponent("audio"), withIntermediateDirectories: true)

            let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
            try FileManager.default.setAttributes([.creationDate: createdAt], ofItemAtPath: second.path)

            let okrs = CustomDictionaryEntry(spoken: "okay ours", replacement: "OKRs")
            let cache = DictionaryPastMeetingTextCache()
            let scans = DictionaryPastMeetingFix.scan(entries: [cloud, okrs], in: meetings, cache: cache)
            assertEqual(scans[cloud]?.meetingCount, 2, "both meetings that say cloud should be found")
            assertEqual(scans[cloud]?.spotCount, 5, "the confirm step counts every spot")
            assertEqual(
                Set(scans[cloud]?.meetingURLs.map(\.lastPathComponent) ?? []),
                [first.lastPathComponent, second.lastPathComponent],
                "summary sidecars and agent files are not meetings"
            )
            assertNil(scans[okrs], "a correction with no past matches is left out")
            assertEqual(DictionaryPastMeetingFix.scan(entries: [cloud], in: meetings, cache: cache)[cloud]?.meetingCount, 2, "a cached count matches")
            assertTrue(DictionaryPastMeetingFix.scan(entries: [cloud], in: meetings, isCancelled: { true }).isEmpty, "a cancelled scan reports nothing")

            let receipt = DictionaryPastMeetingFix.fix(
                cloud,
                allEntries: [cloud, okrs],
                meetingsAt: scans[cloud]?.meetingURLs ?? [],
                backups: backups
            )
            assertEqual(receipt.fixedCount, 2, "both meetings should be fixed")
            assertEqual(receipt.skippedCount, 0, "nothing was busy")
            assertTrue(try String(contentsOf: second, encoding: .utf8).contains("The Claude build is green."), "the fix is saved")
            let savedCreation = try FileManager.default.attributesOfItem(atPath: second.path)[.creationDate] as? Date
            assertEqual(savedCreation, createdAt, "a fix keeps the meeting's creation date so Home's order doesn't change")
            assertNil(DictionaryPastMeetingFix.scan(entries: [cloud], in: meetings, cache: cache)[cloud], "a fixed library has nothing left to offer, even with a warm cache")

            // Undo must survive a relaunch: load the receipt back from disk.
            let reloaded = backups.recentReceipts(meetingsDirectory: meetings)
            assertEqual(reloaded.map(\.id), [receipt.id], "the fix is saved with its backups")

            // A later edit to one meeting must survive undo.
            let newer = try String(contentsOf: first, encoding: .utf8).replacingOccurrences(of: "[Mic/Linus]", with: "[Mic/Lionel]")
            try newer.write(to: first, atomically: true, encoding: .utf8)

            let undo = DictionaryPastMeetingFix.undo(reloaded[0], meetingsDirectory: meetings, backups: backups)
            assertEqual(undo.restoredURLs.map(\.lastPathComponent), [second.lastPathComponent], "only the untouched meeting is put back")
            assertEqual(undo.keptCount, 1, "the meeting edited since is kept")
            assertEqual(undo.busyCount, 0, "nothing was busy")
            assertNil(undo.remaining, "nothing is left to undo")
            assertEqual(try String(contentsOf: second, encoding: .utf8), secondOriginal, "undo restores the file byte for byte")
            assertEqual(try String(contentsOf: first, encoding: .utf8), newer, "the newer edit must survive")
            assertTrue(backups.recentReceipts(meetingsDirectory: meetings).isEmpty, "an undone fix is never offered again")
            assertFalse(FileManager.default.fileExists(atPath: backups.folder(for: receipt.id).path), "an undone fix leaves no backups behind")

            let missing = DictionaryPastMeetingFix.fix(cloud, allEntries: [cloud], meetingsAt: [meetings.appendingPathComponent("gone.md")], backups: backups)
            assertEqual(missing.fixedCount, 0, "a missing meeting is not fixed")
            assertEqual(missing.skippedCount, 1, "a missing meeting is counted as skipped")
            assertFalse(FileManager.default.fileExists(atPath: backups.folder(for: missing.id).path), "a fix that changed nothing leaves no backup")
        }
    }
}

private func pastMeeting(_ transcript: String) -> String {
    "---\ncapture_type: meeting\n---\n\n## Transcript\n\n\(transcript)\n"
}

private func pastMeetingFixMarkdown() -> String {
    """
    ---
    title: "Cloud sync review"
    capture_id: "297F08B7-62AE-4291-9EA3-41EB0B17A64A"
    capture_type: meeting
    speakers:
      - id: "1"
        channel: system
        name: "Cloud"
        source: user_manual
    ---

    # Cloud sync review

    Recorded Apr 25, 2026 at 12:18 PM  •  31 sec  •  20 words  •  3 turns

    ## Transcript

    **00:00**  [Mic/Linus]
    I asked Cloud about it. Cloud said yes.

    **00:12**  [System/Cloud]
    Cloudy weather, cloud storage.

    **00:26**  [Mic/Linus]
    Then Cloud's answer came back.

    ## Notes

    - Move cloud storage to https://cloud.google.com/storage
    - Ask Cloud about pricing
    """
}

private func withTemporaryPastMeetingDirectory(_ body: (URL) throws -> Void) {
    let fm = FileManager.default
    let root = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
        .appendingPathComponent("build/dictionary-past-meeting-fix-tests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    do {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try body(root)
    } catch {
        assertTrue(false, "past meeting fix fixture failed: \(error)")
    }
    try? fm.removeItem(at: root)
}
