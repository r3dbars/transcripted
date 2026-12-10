// A saved meeting's full page inside Meetings (MeetingPagePresentation):
// opening a saved meeting shows its page while failed rows still open in
// place, Back lands on the meeting's row, a rename keeps the same page up,
// the transcript follows the spoken line calmly, speaker names fit, and
// the page's date line and transcript header. Fictional ids only.

import Foundation

@MainActor
func testMeetingPageNavigation() async {
    typealias Page = MeetingPagePresentation
    struct Row: Equatable { let id: String; let title: String }

    let standup = "/library/meetings/2026-11-16 Standup.md"
    let renamed = "/library/meetings/2026-11-16 Planning.md"
    let failedKey = MeetingsPageOpenState.failedMeetingKey(UUID())

    runSuite("Opening a saved meeting shows its own page; nothing open shows the list") {
        assertEqual(Page.route(openID: nil), .list)
        assertEqual(Page.route(openID: ""), .list, "an empty id is not a meeting")
        assertEqual(Page.route(openID: standup), .meeting(id: standup))
    }

    runSuite("Failed meetings keep opening in place in the list, not as a page") {
        assertTrue(Page.isFailedMeetingKey(failedKey), "the shell's failed-row key is recognised")
        assertEqual(Page.route(openID: failedKey), .list)
        assertTrue(!Page.isFailedMeetingKey(standup), "a transcript path is never a failed-row key")
    }

    runSuite("The open slot drives the page: open, then close") {
        var state = MeetingsPageOpenState()
        var openID: String? = MeetingsPageOpenState.nextOpenID(current: nil, tapped: standup)
        state.sync(openID: openID)
        assertEqual(Page.route(openID: openID), .meeting(id: standup))

        // Tapping the same meeting's card again would close it (the list's
        // toggle); Back goes through the same slot.
        openID = MeetingsPageOpenState.nextOpenID(current: openID, tapped: standup)
        state.sync(openID: openID)
        assertEqual(Page.route(openID: openID), .list)
        assertFalse(state.isTranscriptShown(for: standup), "the next open starts fresh")
    }

    runSuite("Back lands on the row of the meeting that was open") {
        assertEqual(Page.returnRowID(previousOpenID: standup, newOpenID: nil), standup)
        assertNil(Page.returnRowID(previousOpenID: standup, newOpenID: renamed),
                  "moving to another meeting (or a rename) is not Back")
        assertNil(Page.returnRowID(previousOpenID: failedKey, newOpenID: nil),
                  "a failed row never had a page, so nothing to return to")
        assertNil(Page.returnRowID(previousOpenID: nil, newOpenID: nil))
    }

    runSuite("The page draws the open meeting from the listed rows") {
        let rows = [Row(id: standup, title: "Standup"), Row(id: "/library/meetings/other.md", title: "Other")]
        let shown = Page.resolve(openID: standup, renamedFromID: nil, listed: rows, lastShown: nil, id: \.id)
        assertEqual(shown?.title, "Standup")
        assertNil(Page.resolve(openID: "/library/meetings/gone.md", renamedFromID: nil, listed: rows, lastShown: nil, id: \.id),
                  "a meeting no longer listed (deleted, or held for Undo) sends Meetings back to the list")
    }

    runSuite("A rename keeps the same page up while the list catches up") {
        var state = MeetingsPageOpenState()
        state.sync(openID: standup)
        state.followRename(from: standup, to: renamed)
        let oldRow = Row(id: standup, title: "Standup")

        // The list still holds the row under its old path.
        let duringScan = Page.resolve(openID: renamed, renamedFromID: state.renamedFromID, listed: [oldRow], lastShown: oldRow, id: \.id)
        assertEqual(duringScan, oldRow)

        // The old row is gone and the new one isn't listed yet.
        let between = Page.resolve(openID: renamed, renamedFromID: state.renamedFromID, listed: [], lastShown: oldRow, id: \.id)
        assertEqual(between, oldRow, "the page keeps what it last drew instead of flashing back to the list")

        // The new row arrives and wins.
        let newRow = Row(id: renamed, title: "Planning")
        let after = Page.resolve(openID: renamed, renamedFromID: state.renamedFromID, listed: [newRow], lastShown: oldRow, id: \.id)
        assertEqual(after, newRow)

        // A last-drawn meeting that is neither id never stands in.
        let stranger = Row(id: "/library/meetings/stranger.md", title: "Stranger")
        assertNil(Page.resolve(openID: renamed, renamedFromID: nil, listed: [], lastShown: stranger, id: \.id))
    }

    runSuite("The transcript follows the spoken line without moving the page every line") {
        // A 600 pt viewport scrolled to 1,000: the calm band is 1,072...1,444.
        assertFalse(Page.needsFollowScroll(lineTop: 1_200, lineBottom: 1_240, visibleTop: 1_000, visibleHeight: 600),
                    "a line in the reading band stays put")
        assertTrue(Page.needsFollowScroll(lineTop: 1_420, lineBottom: 1_470, visibleTop: 1_000, visibleHeight: 600),
                   "a line running low brings the page along")
        assertTrue(Page.needsFollowScroll(lineTop: 1_030, lineBottom: 1_060, visibleTop: 1_000, visibleHeight: 600),
                   "a line near the top edge is brought back down")
        assertTrue(Page.needsFollowScroll(lineTop: 3_000, lineBottom: 3_040, visibleTop: 1_000, visibleHeight: 600),
                   "a line off screen is scrolled to")
        assertTrue(Page.needsFollowScroll(lineTop: nil, lineBottom: nil, visibleTop: 0, visibleHeight: 600),
                   "a line not laid out yet is scrolled to")
        let landing = Page.followAnchorFraction
        assertTrue(landing > Page.followBandTopFraction && landing < Page.followBandBottomFraction,
                   "a followed line lands inside the calm band, so the next follow waits")

        assertTrue(Page.laysOutEagerly(lineCount: 9))
        assertTrue(Page.laysOutEagerly(lineCount: Page.eagerLineLimit))
        assertFalse(Page.laysOutEagerly(lineCount: Page.eagerLineLimit + 1), "a very long transcript lays out lazily")

        assertTrue(Page.scrollIsJump(from: nil, to: 3))
        assertTrue(Page.scrollIsJump(from: 2, to: 40), "a long jump lands at once")
        assertFalse(Page.scrollIsJump(from: 10, to: 11), "the next line animates")
    }

    runSuite("Speaker names fit their column") {
        assertEqual(Page.nameColumnWidth(widestName: 0), 68, "no names keeps the old column")
        assertEqual(Page.nameColumnWidth(widestName: 30), 68, "\"You\" keeps the old column")
        assertEqual(Page.nameColumnWidth(widestName: 58.2), 73, "\"Person 2\" gets room for its last letter and the chevron")
        assertEqual(Page.nameColumnWidth(widestName: 400), 156, "a very long name stops at the cap and truncates")
        assertEqual(Page.nameColumnWidth(widestName: 400, maximum: 120), 120, "the narrower card has its own cap")
    }

    runSuite("The page says when the meeting was, and how long the transcript is") {
        let pacific = TimeZone(identifier: "America/Los_Angeles")!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = pacific
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 18, hour: 15))!
        let clock = MeetingsPageClock(now: now, locale: Locale(identifier: "en_US"), timeZone: pacific)
        let start = calendar.date(from: DateComponents(year: 2026, month: 11, day: 16, hour: 14))!
        let line = Page.dateLine(start: start, end: start.addingTimeInterval(42 * 60), clock: clock)
        assertTrue(line.hasPrefix("Monday, Nov 16 \u{00B7} "), "the day comes first: \(line)")
        assertTrue(line.hasSuffix(" \u{00B7} 42m"), "the length comes last: \(line)")
        let noEnd = Page.dateLine(start: start, end: nil, clock: clock)
        assertFalse(noEnd.hasSuffix("m"), "no length without an end: \(noEnd)")

        assertEqual(Page.transcriptHeader(lineCount: nil), "Transcript")
        assertEqual(Page.transcriptHeader(lineCount: 1), "Transcript \u{00B7} 1 line")
        assertEqual(Page.transcriptHeader(lineCount: 214), "Transcript \u{00B7} 214 lines")
    }
}
