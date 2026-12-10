// PageScaffoldPresentationTests.swift
// The one-line status sentence under every page title: plain words, amber
// only for a clause that needs the person, nothing when there is nothing to say.
// Also the header counts: what they count, and when they read the library.

import Foundation

@MainActor
func testPageScaffoldPresentation() async {
    runSuite("PageStatus — one plain sentence") {
        let status = PageStatus.make(plain: "Voices stay on this Mac.")
        assertEqual(status?.plainText, "Voices stay on this Mac.", "a plain status reads as its sentence")
        assertEqual(status?.clauses.map(\.needsAttention), [false], "a plain clause is not amber")
    }

    runSuite("PageStatus — an attention clause follows the plain one") {
        let status = PageStatus.make(plain: "142 meetings", attention: "3 voices to name")
        assertEqual(
            status?.plainText,
            "142 meetings \u{00B7} 3 voices to name",
            "clauses join with a middle dot"
        )
        assertEqual(
            status?.clauses.map(\.needsAttention),
            [false, true],
            "only the clause that needs the person is attention"
        )
    }

    runSuite("PageStatus — attention alone is the whole sentence") {
        let status = PageStatus.make(attention: "1 meeting couldn't finish")
        assertEqual(status?.plainText, "1 meeting couldn't finish", "no leading separator")
        assertEqual(status?.clauses.map(\.needsAttention), [true], "the lone clause is attention")
    }

    runSuite("PageStatus — blank clauses leave no status") {
        assertNil(PageStatus.make(), "a page with nothing to say shows no status line")
        assertNil(PageStatus.make(plain: "   ", attention: "\n"), "whitespace is not a clause")
        assertEqual(
            PageStatus.make(plain: "  38 people  ", attention: "")?.plainText,
            "38 people",
            "a blank clause is dropped and the rest is trimmed"
        )
    }

    runSuite("PageCountLine - plural nouns and hours") {
        func totals(_ meetings: Int, _ seconds: Int = 0, dictations: Int = 0) -> StatsLibraryTotals {
            StatsLibraryTotals(meetings: meetings, meetingSeconds: seconds, dictations: dictations)
        }
        assertEqual(PageCountLine.meetings(totals(142, 61 * 3600)), "142 meetings \u{00B7} 61 hours", "the header example")
        assertEqual(PageCountLine.meetings(totals(1, 3600)), "1 meeting \u{00B7} 1 hour", "one of each is singular")
        assertEqual(PageCountLine.meetings(totals(3, 42 * 60)), "3 meetings \u{00B7} 42 min", "under an hour reads in minutes")
        assertEqual(PageCountLine.meetings(totals(2, 20)), "2 meetings", "no length clause when nothing was timed")
        assertEqual(PageCountLine.dictations(totals(0, dictations: 1)), "1 dictation", "one dictation")
        assertEqual(PageCountLine.dictations(totals(0, dictations: 38)), "38 dictations", "many dictations")
        assertEqual(PageCountLine.people(1), "1 person", "one person")
        assertEqual(PageCountLine.people(38), "38 people", "many people")
    }

    runSuite("PageCountLine - nothing while loading or empty") {
        assertNil(PageCountLine.meetings(nil), "no count while the totals are loading")
        assertNil(PageCountLine.meetings(StatsLibraryTotals.empty), "no count for an empty library")
        assertNil(PageCountLine.dictations(nil), "no dictation count while loading")
        assertNil(PageCountLine.dictations(StatsLibraryTotals.empty), "no dictation count when none")
        assertNil(PageCountLine.people(nil), "no people count while loading")
        assertNil(PageCountLine.people(0), "no people count when none")
        assertNil(PageStatus.make(count: PageCountLine.people(0)), "an empty page has no status line")
        assertEqual(
            PageStatus.make(count: "38 people", plain: "Voices stay on this Mac.")?.plainText,
            "38 people \u{00B7} Voices stay on this Mac.",
            "the count leads the sentence"
        )
        assertEqual(
            PageStatus.make(count: "3 meetings", attention: "1 to name")?.clauses.map(\.needsAttention),
            [false, true],
            "the count is quiet, the ask is amber"
        )
    }

    runSuite("PageScaffoldLayout — one rhythm for every page") {
        assertEqual(PageScaffoldLayout.contentSpacing, 24, "title block to content")
        assertEqual(PageScaffoldLayout.statusSpacing, 8, "title row to status line")
        assertEqual(PageScaffoldLayout.controlSpacing, 8, "between the title and its controls")
    }

    runSuite("PageCountLine - length rounds at the minute and hour edges") {
        assertNil(PageCountLine.length(seconds: 59), "under a minute has no length clause")
        assertEqual(PageCountLine.length(seconds: 60), "1 min", "one minute")
        assertEqual(PageCountLine.length(seconds: 3_569), "59 min", "just under 59.5 min stays in minutes")
        assertEqual(PageCountLine.length(seconds: 3_570), "1 hour", "59.5 min reads as an hour, never \"60 min\"")
        assertEqual(PageCountLine.length(seconds: 5_399), "1 hour", "just under an hour and a half")
        assertEqual(PageCountLine.length(seconds: 5_400), "2 hours", "an hour and a half rounds up")
        assertNil(PageCountLine.length(seconds: -10), "a negative length says nothing")
        assertNil(PageCountLine.people(-1), "a negative count says nothing")
    }

    runSuite("LibraryTotalsTally - counts what Stats counts") {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let tally = LibraryTotalsTally.make(
            meetings: [
                (id: "/m/a.md", fact: TodayMeetingFact(date: now.addingTimeInterval(-7_200), durationSeconds: 3_600)),
                (id: "/m/untimed.md", fact: TodayMeetingFact(date: now.addingTimeInterval(-600), durationSeconds: nil)),
                (id: "/m/negative.md", fact: TodayMeetingFact(date: now.addingTimeInterval(-600), durationSeconds: -50)),
                (id: "/m/future.md", fact: TodayMeetingFact(date: now.addingTimeInterval(60), durationSeconds: 900)),
            ],
            dictationDays: [
                TodayDictationDayFact(day: now.addingTimeInterval(-86_400 * 3), entries: 4, words: 100),
                TodayDictationDayFact(day: now, entries: 2, words: 10),
                TodayDictationDayFact(day: now.addingTimeInterval(86_400 * 2), entries: 9, words: 90),
                TodayDictationDayFact(day: now, entries: 0, words: 0),
            ],
            now: now,
            calendar: calendar
        )
        assertEqual(
            tally.totals(),
            StatsLibraryTotals(meetings: 3, meetingSeconds: 3_600, dictations: 6),
            "a future-stamped meeting and a future dictation day don't count; an untimed meeting still does"
        )
        assertEqual(LibraryTotalsTally.empty.totals(), StatsLibraryTotals.empty, "an empty library counts nothing")
    }

    runSuite("LibraryTotalsTally - a delete waiting on Undo leaves the count with its row") {
        let tally = LibraryTotalsTally(meetingSecondsByID: ["/m/a.md": 3_600, "/m/b.md": 1_200], dictations: 2)
        assertEqual(
            tally.totals(excludingMeetingIDs: ["/m/a.md"]),
            StatsLibraryTotals(meetings: 1, meetingSeconds: 1_200, dictations: 2),
            "the pending meeting and its length come off"
        )
        assertEqual(
            tally.totals(excludingMeetingIDs: ["/m/gone-already.md", "dictation-undo:1"]),
            tally.totals(),
            "an id the read didn't count (already re-read, or a dictation undo) subtracts nothing"
        )
        assertEqual(
            PageCountLine.meetings(
                LibraryTotalsTally(meetingSecondsByID: ["/m/a.md": 2_520], dictations: 0)
                    .totals(excludingMeetingIDs: ["/m/a.md"])
            ),
            nil,
            "deleting the only meeting leaves no count over the empty state"
        )
    }

    await runSuite("LibraryTotalsModel - reads only when shown and the library changed") {
        let probe = LibraryTotalsLoaderProbe()
        let center = NotificationCenter()
        let model = LibraryTotalsModel(loader: probe.loader, notificationCenter: center)

        model.noteLibraryChange()
        await model.settle()
        assertEqual(probe.loads, 0, "a hidden page never reads")
        assertNil(model.tally, "no count before the first read")

        model.setShown(true)
        await model.settle()
        assertEqual(probe.loads, 1, "showing Meetings reads once")
        assertEqual(model.tally, probe.tally, "the read's tally is published")

        model.setShown(false)
        model.setShown(true)
        await model.settle()
        assertEqual(probe.loads, 1, "a page switch with no library change reads nothing")

        center.post(name: .dictationTranscriptDidSave, object: nil)
        await waitForLoads(probe, model: model, atLeast: 2)
        assertEqual(probe.loads, 2, "a dictation save while shown reads again")

        model.setShown(false)
        center.post(name: .meetingCaptureArtifactsDidChange, object: nil)
        await yieldToMainActor()
        await model.settle()
        assertEqual(probe.loads, 2, "a change while hidden waits")
        model.setShown(true)
        await model.settle()
        assertEqual(probe.loads, 3, "coming back after a change reads it")
    }

    await runSuite("LibraryTotalsModel - one dictation save costs one read") {
        let probe = LibraryTotalsLoaderProbe()
        let center = NotificationCenter()
        let model = LibraryTotalsModel(loader: probe.loader, notificationCenter: center)
        model.setShown(true)
        await model.settle()
        assertEqual(probe.loads, 1, "the first show reads once")

        center.post(name: .dictationTranscriptDidSave, object: nil)
        await waitForLoads(probe, model: model, atLeast: 2)
        await yieldToMainActor()
        await model.settle()
        assertEqual(probe.loads, 2, "a single save reads the library once, with no trailing repeat")
    }

    await runSuite("LibraryTotalsModel - changes during a read coalesce into one more read") {
        let probe = LibraryTotalsLoaderProbe()
        let model = LibraryTotalsModel(loader: probe.loader, notificationCenter: NotificationCenter())
        probe.hold()
        model.setShown(true)
        model.noteLibraryChange()
        model.noteLibraryChange()
        probe.release()
        await model.settle()
        assertEqual(probe.loads, 2, "two saves during one read cost one trailing read, not two")
    }

    await runSuite("LibraryTotalsModel - a moved library drops the old counts") {
        let probe = LibraryTotalsLoaderProbe()
        let model = LibraryTotalsModel(loader: probe.loader, notificationCenter: NotificationCenter())
        model.setShown(true)
        await model.settle()
        assertEqual(model.tally, probe.tally, "loaded")
        probe.hold()
        model.libraryDidMove()
        assertNil(model.tally, "no old-folder count while the new folder is read")
        probe.release()
        await model.settle()
        assertEqual(probe.loads, 2, "the new folder is read")
        assertEqual(model.tally, probe.tally, "and its count shows")
    }

    await runSuite("LibraryTotalsModel - a failed read shows no count and doesn't spin") {
        let probe = LibraryTotalsLoaderProbe()
        probe.fails = true
        let model = LibraryTotalsModel(loader: probe.loader, notificationCenter: NotificationCenter())
        model.setShown(true)
        await model.settle()
        assertEqual(probe.loads, 1, "one attempt")
        assertNil(model.tally, "no count from a failed read")
        probe.fails = false
        model.setShown(false)
        model.setShown(true)
        await model.settle()
        assertEqual(probe.loads, 2, "the next visit tries again")
        assertEqual(model.tally, probe.tally, "and shows the count")
    }

    runSuite("Meetings list vs header - 12 meetings: first page holds 10, the count says 12, the rest load on request") {
        withLibraryFixture { root in
            let folder = root.appendingPathComponent("meetings", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for number in 1...12 {
                let label = String(format: "%02d", number)
                let markdown = """
                ---
                title: "Fixture Meeting \(label)"
                capture_type: meeting
                date: "2026-05-\(label)"
                time: "12:00:00"
                duration: "30:00"
                ---

                # Fixture Meeting \(label)

                ## Full Transcript

                [00:04] [System/Guest One] Synthetic words.
                """
                try markdown.write(
                    to: folder.appendingPathComponent("fixture-\(label).md"), atomically: false, encoding: .utf8
                )
            }
            // The header counts the whole library...
            let index = RecentMeetingsScanner.loadTodayIndex(directory: folder, cache: nil) ?? []
            assertEqual(index.count, 12, "the header counts every meeting")
            // ...the list reads one page plus one, to know there is more.
            let firstPage = RecentMeetingsScanner.loadRecentWithDiagnosis(limit: 11, directory: folder, cache: nil).items
            assertEqual(firstPage.count, 11, "a first page of 10 sees that more exist")
            assertEqual(firstPage.first?.title, "Fixture Meeting 12", "newest first")
            let all = RecentMeetingsScanner.loadRecentWithDiagnosis(limit: 21, directory: folder, cache: nil).items
            assertEqual(all.count, 12, "loading more reaches every meeting")
            assertEqual(
                Set(all.map(\.title)),
                Set((1...12).map { "Fixture Meeting " + String(format: "%02d", $0) }),
                "the oldest two are reachable, not lost"
            )
        }
    }

    await runSuite("LibraryFolderWatcher - files that arrive from outside are heard") {
        await withLibraryFixtureAsync { root in
            let meetings = root.appendingPathComponent("meetings", isDirectory: true)
            let dictations = root.appendingPathComponent("dictations", isDirectory: true)
            for folder in [meetings, dictations] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            let heard = HeardCount()
            let listener = listen(to: [meetings, dictations], within: root, count: heard)
            defer { listener.cancel() }
            let inMeetings = await pollUntilHeard(heard) { attempt in
                writeFile(in: meetings, attempt: attempt)
            }
            assertTrue(inMeetings, "a file written into meetings is reported")
            let inDictations = await pollUntilHeard(heard) { attempt in
                writeFile(in: dictations, attempt: attempt)
            }
            assertTrue(inDictations, "a file written into dictations is reported")
        }
    }

    await runSuite("Library watch - the app's own save reads the library once; a file from outside still re-reads") {
        await withLibraryFixtureAsync { root in
            let meetings = root.appendingPathComponent("meetings", isDirectory: true)
            let dictations = root.appendingPathComponent("dictations", isDirectory: true)
            for folder in [meetings, dictations] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            let center = NotificationCenter()
            let probe = LibraryTotalsLoaderProbe()
            let model = LibraryTotalsModel(loader: probe.loader, notificationCenter: center)
            model.setShown(true)
            await model.settle()
            let bursts = BurstLog()
            // The shell's wiring: a burst from outside marks the counts stale.
            let watch = startLibraryWatch(folders: [meetings, dictations], within: root, center: center) { fromOutside in
                bursts.note(fromOutside: fromOutside)
                if fromOutside { model.noteLibraryChange() }
            }
            defer { watch.cancel() }

            // The watch arms asynchronously; an outside file proves it's live.
            let heardOutside = await pollUntilBurst(bursts) { attempt in
                writeFile(in: meetings, attempt: attempt)
            }
            assertTrue(heardOutside, "a file arriving from outside is heard")
            await waitUntilBurstsQuiet(bursts)
            await model.settle()
            assertEqual(bursts.outside, bursts.total, "an outside file counts as outside")
            let beforeSave = probe.loads

            // One in-app dictation save: the writer renames its day file into
            // dictations/, then the app posts its save notification.
            let burstsBeforeSave = bursts.total
            _ = try DictationTranscriptWriter.save(
                text: "Synthetic fixture words for one save.",
                sourceAppName: "Fixture App",
                sourceBundleID: nil,
                delivery: .pasted,
                directory: dictations
            )
            center.post(name: .dictationTranscriptDidSave, object: nil)
            let heardSave = await waitForBurst(bursts, after: burstsBeforeSave)
            assertTrue(heardSave, "the watch hears the app's own write")
            await waitUntilBurstsQuiet(bursts)
            await waitForLoads(probe, model: model, atLeast: beforeSave + 1)
            await yieldToMainActor()
            await model.settle()
            assertEqual(probe.loads, beforeSave + 1, "one in-app dictation save reads the library once")

            // A rename the shell refreshes for itself (no save notification).
            let beforeRename = probe.loads
            let burstsBeforeRename = bursts.total
            let renamed = meetings.appendingPathComponent("renamed-by-app.md")
            try FileManager.default.moveItem(at: meetings.appendingPathComponent("extracted-0.md"), to: renamed)
            model.noteLibraryChange()
            center.post(name: .captureLibraryChangedByApp, object: nil)
            let heardRename = await waitForBurst(bursts, after: burstsBeforeRename)
            assertTrue(heardRename, "the watch hears the app's own rename")
            await waitUntilBurstsQuiet(bursts)
            await yieldToMainActor()
            await model.settle()
            assertEqual(probe.loads, beforeRename + 1, "an in-app rename reads the library once")

            // A file synced in from outside, with no notification, still re-reads.
            let beforeOutside = probe.loads
            let burstsBeforeOutside = bursts.total
            try "x".write(to: dictations.appendingPathComponent("synced-in.md"), atomically: true, encoding: .utf8)
            let heardSync = await waitForBurst(bursts, after: burstsBeforeOutside)
            assertTrue(heardSync, "the watch hears a file from outside")
            await waitForLoads(probe, model: model, atLeast: beforeOutside + 1)
            await model.settle()
            assertEqual(probe.loads, beforeOutside + 1, "a file from outside re-reads the library")
        }
    }

    await runSuite("LibraryFolderWatcher - the watch follows a folder that disappears and returns") {
        await withLibraryFixtureAsync { root in
            let meetings = root.appendingPathComponent("meetings", isDirectory: true)
            try FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
            let heard = HeardCount()
            let listener = listen(to: [meetings], within: root, count: heard)
            defer { listener.cancel() }
            // Alternate remove and create until one is heard (the watch arms
            // asynchronously, so an early change can be missed).
            let sawFolderChange = await pollUntilHeard(heard) { _ in
                if FileManager.default.fileExists(atPath: meetings.path) {
                    try? FileManager.default.removeItem(at: meetings)
                } else {
                    try? FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
                }
            }
            assertTrue(sawFolderChange, "removing or creating the folder is reported")
            try FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
            await waitUntilQuiet(heard)
            // A file inside the new folder is only visible to a watch that
            // moved back onto the folder, which is what rearming does.
            let sawFileInside = await pollUntilHeard(heard) { attempt in
                writeFile(in: meetings, attempt: attempt)
            }
            assertTrue(sawFileInside, "a file in the recreated folder is reported")
        }
    }

    await runSuite("LibraryFolderWatcher - a missing folder is heard through the nearest existing ancestor") {
        await withLibraryFixtureAsync { root in
            let nested = root.appendingPathComponent("a/b/meetings", isDirectory: true)
            let heard = HeardCount()
            let listener = listen(to: [nested], within: root, count: heard)
            defer { listener.cancel() }
            // The watch sits on the root; creating the first missing level is heard.
            let heardCreate = await pollUntilHeard(heard) { _ in
                let top = root.appendingPathComponent("a", isDirectory: true)
                if FileManager.default.fileExists(atPath: top.path) {
                    try? FileManager.default.removeItem(at: top)
                } else {
                    try? FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
                }
            }
            assertTrue(heardCreate, "a deep folder appearing is reported")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            await waitUntilQuiet(heard)
            let heardInside = await pollUntilHeard(heard) { attempt in
                writeFile(in: nested, attempt: attempt)
            }
            assertTrue(heardInside, "the watch moved down onto the folder that appeared")
        }
    }

    await runSuite("LibraryFolderWatcher - the watch recovers when the library root is deleted and comes back") {
        await withLibraryFixtureAsync { fixture in
            // The library root sits inside the fixture so the root itself can go.
            let library = fixture.appendingPathComponent("library", isDirectory: true)
            let meetings = library.appendingPathComponent("meetings", isDirectory: true)
            let dictations = library.appendingPathComponent("dictations", isDirectory: true)
            for folder in [meetings, dictations] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            let heard = HeardCount()
            let listener = listen(to: [meetings, dictations], within: library, count: heard)
            defer { listener.cancel() }
            let armed = await pollUntilHeard(heard) { attempt in writeFile(in: meetings, attempt: attempt) }
            assertTrue(armed, "the watch hears the library before the root goes")
            try FileManager.default.removeItem(at: library)
            let quietWhileGone = await waitUntilQuiet(heard)
            assertTrue(quietWhileGone, "a missing library root does not report changes over and over")
            try FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
            _ = await waitUntilQuiet(heard)
            let heardInside = await pollUntilHeard(heard) { attempt in writeFile(in: meetings, attempt: attempt) }
            assertTrue(heardInside, "a file in the recreated library is reported")
        }
    }

    await runSuite("LibraryFolderWatcher - the watch follows the library path when the root is replaced") {
        await withLibraryFixtureAsync { fixture in
            let library = fixture.appendingPathComponent("library", isDirectory: true)
            let meetings = library.appendingPathComponent("meetings", isDirectory: true)
            try FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
            let heard = HeardCount()
            let listener = listen(to: [meetings], within: library, count: heard)
            defer { listener.cancel() }
            let armed = await pollUntilHeard(heard) { attempt in writeFile(in: meetings, attempt: attempt) }
            assertTrue(armed, "the watch hears the library before it is replaced")
            // Move the whole root aside and put a fresh library at its path.
            // The old folders still exist (under the moved root), so only a
            // watch on the root itself can tell the path now means something else.
            let movedAside = fixture.appendingPathComponent("library-old", isDirectory: true)
            try FileManager.default.moveItem(at: library, to: movedAside)
            try FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
            _ = await waitUntilQuiet(heard)
            let heardInside = await pollUntilHeard(heard) { attempt in writeFile(in: meetings, attempt: attempt) }
            assertTrue(heardInside, "a file in the replacement library is reported")
        }
    }
}

private let pollAttempts = 40
private let pollSpacingNanoseconds: UInt64 = 250_000_000

private func listen(to folders: [URL], within root: URL, count: HeardCount) -> Task<Void, Never> {
    let stream = LibraryFolderWatcher.changes(in: folders, within: root, settleInterval: 0.02)
    return Task.detached {
        for await _ in stream { count.bump() }
    }
}

/// The shell's watch, on a private notification center.
@MainActor
private func startLibraryWatch(
    folders: [URL], within root: URL, center: NotificationCenter,
    onBurst: @escaping @MainActor (_ fromOutside: Bool) -> Void
) -> Task<Void, Never> {
    Task { @MainActor in
        await LibraryOutsideChangeFilter.watch(
            folders: folders, within: root, notificationCenter: center, settleInterval: 0.05, onBurst: onBurst
        )
    }
}

@MainActor
private final class BurstLog {
    private(set) var total = 0
    private(set) var outside = 0
    func note(fromOutside: Bool) {
        total += 1
        if fromOutside { outside += 1 }
    }
}

/// Keeps making the change until one more burst arrives, capped.
@MainActor
private func pollUntilBurst(_ bursts: BurstLog, makeChange: (Int) -> Void) async -> Bool {
    let baseline = bursts.total
    for attempt in 0..<pollAttempts {
        makeChange(attempt)
        try? await Task.sleep(nanoseconds: pollSpacingNanoseconds)
        if bursts.total > baseline { return true }
    }
    return false
}

/// Waits, by outcome and bounded, for a burst after `count`.
@MainActor
private func waitForBurst(_ bursts: BurstLog, after count: Int) async -> Bool {
    for _ in 0..<pollAttempts where bursts.total <= count {
        try? await Task.sleep(nanoseconds: pollSpacingNanoseconds)
    }
    return bursts.total > count
}

/// Lets a burst finish arriving before the next step. Bounded.
@MainActor
private func waitUntilBurstsQuiet(_ bursts: BurstLog) async {
    var last = bursts.total
    var quietTicks = 0
    for _ in 0..<pollAttempts where quietTicks < 3 {
        try? await Task.sleep(nanoseconds: pollSpacingNanoseconds)
        quietTicks = bursts.total == last ? quietTicks + 1 : 0
        last = bursts.total
    }
}

private func writeFile(in folder: URL, attempt: Int) {
    try? "x".write(to: folder.appendingPathComponent("extracted-\(attempt).md"), atomically: false, encoding: .utf8)
}

/// Waits for one more value than the count had at the start, by outcome: it
/// keeps making the change until the value arrives, capped at a fixed number
/// of attempts. Changes are spaced far wider than the settle interval, so each
/// one can finish settling instead of postponing the value.
@MainActor
private func pollUntilHeard(_ heard: HeardCount, makeChange: (Int) -> Void) async -> Bool {
    let baseline = heard.value
    for attempt in 0..<pollAttempts {
        makeChange(attempt)
        try? await Task.sleep(nanoseconds: pollSpacingNanoseconds)
        if heard.value > baseline { return true }
    }
    return false
}

/// Lets earlier events finish settling (and the watch rearm) so they can't be
/// mistaken for the change under test. Bounded; a quiet stretch ends it early.
/// Returns whether the values stopped coming before the bound ran out.
@MainActor
@discardableResult
private func waitUntilQuiet(_ heard: HeardCount) async -> Bool {
    var last = heard.value
    var quietTicks = 0
    for _ in 0..<pollAttempts where quietTicks < 3 {
        try? await Task.sleep(nanoseconds: pollSpacingNanoseconds)
        let now = heard.value
        quietTicks = now == last ? quietTicks + 1 : 0
        last = now
    }
    return quietTicks >= 3
}

private final class HeardCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func bump() { lock.withLock { count += 1 } }
}

/// A temp root this test owns; removed afterwards only if it is still the
/// directly-owned fixture folder under the temp directory.
private func withLibraryFixture(_ body: (URL) throws -> Void) {
    let root = ownedFixtureRoot()
    do {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try body(root)
    } catch { assertTrue(false, "library fixture failed") }
    removeOwnedFixture(root)
}

@MainActor
private func withLibraryFixtureAsync(_ body: (URL) async throws -> Void) async {
    let root = ownedFixtureRoot()
    do {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try await body(root)
    } catch { assertTrue(false, "library fixture failed") }
    removeOwnedFixture(root)
}

private func ownedFixtureRoot() -> URL {
    FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("library-fixture-\(UUID().uuidString)", isDirectory: true)
}

private func removeOwnedFixture(_ root: URL) {
    guard root.lastPathComponent.hasPrefix("library-fixture-"),
          root.deletingLastPathComponent() == FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
    else { return }
    try? FileManager.default.removeItem(at: root)
}

/// A fake library read: counts calls, can fail, and can hold a read open.
private final class LibraryTotalsLoaderProbe: @unchecked Sendable {
    let tally = LibraryTotalsTally(meetingSecondsByID: ["/m/a.md": 60], dictations: 3)
    private let lock = NSLock()
    private var loadCount = 0
    private var shouldFail = false
    private var gate: DispatchSemaphore?

    var loads: Int { lock.withLock { loadCount } }
    var fails: Bool {
        get { lock.withLock { shouldFail } }
        set { lock.withLock { shouldFail = newValue } }
    }

    func hold() { lock.withLock { gate = DispatchSemaphore(value: 0) } }
    func release() {
        let held = lock.withLock { () -> DispatchSemaphore? in
            defer { gate = nil }
            return gate
        }
        held?.signal()
    }

    var loader: LibraryTotalsModel.Loader {
        { [self] _ in
            let (held, fail) = lock.withLock { () -> (DispatchSemaphore?, Bool) in
                loadCount += 1
                return (gate, shouldFail)
            }
            held?.wait()
            return fail ? nil : LibraryTotalsScan(tally: tally, meetingIndex: [:])
        }
    }
}

@MainActor
private func yieldToMainActor() async {
    for _ in 0..<20 { await Task.yield() }
}

/// Notifications hop to the main actor before the model reads; wait for that
/// hop by outcome (a bounded number of yields), never by elapsed time.
@MainActor
private func waitForLoads(_ probe: LibraryTotalsLoaderProbe, model: LibraryTotalsModel, atLeast count: Int) async {
    for _ in 0..<200 where probe.loads < count {
        await Task.yield()
        await model.settle()
    }
    await model.settle()
}
