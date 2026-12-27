// MeetingPagePresentation.swift
// Rules for a saved meeting's full page inside Meetings (a prototype for the
// owner to judge): which page the Meetings tab shows for the shell's one open
// slot, which meeting the page draws while a rename settles, where Back
// lands in the list, when the transcript follows the playhead, how wide
// the speaker column is, and the page's words. Foundation-pure, so the fast tests check it directly.

import Foundation

/// What the Meetings tab shows for the shell's open slot.
enum MeetingPageRoute: Equatable {
    /// The day-grouped list (nothing open, or a failed row open in place).
    case list
    /// A saved meeting's own page.
    case meeting(id: String)
}

enum MeetingPagePresentation {
    /// Saved meetings open as a page; failed rows still open in place in the
    /// list, keyed by `MeetingsPageOpenState.failedMeetingKey`.
    static func route(openID: String?) -> MeetingPageRoute {
        guard let openID, !openID.isEmpty, !isFailedMeetingKey(openID) else { return .list }
        return .meeting(id: openID)
    }

    static func isFailedMeetingKey(_ id: String) -> Bool {
        // `MeetingsPageOpenState.failedMeetingKey` (a path never starts so).
        id.hasPrefix("failed-meeting:")
    }

    /// The meeting the page draws. The open id first; while a rename settles
    /// the list can still hold the row under its old path; and between the
    /// rename and the next scan the row can be gone for a moment, so the one
    /// the page last drew under either id keeps the page up instead of
    /// flashing back to the list. Nil sends Meetings back to the list.
    static func resolve<Item>(
        openID: String,
        renamedFromID: String?,
        listed: [Item],
        lastShown: Item?,
        id: (Item) -> String
    ) -> Item? {
        if let match = listed.first(where: { id($0) == openID }) { return match }
        if let renamedFromID, let match = listed.first(where: { id($0) == renamedFromID }) { return match }
        if let lastShown, id(lastShown) == openID || id(lastShown) == renamedFromID {
            return lastShown
        }
        return nil
    }

    /// Where the list lands after Back: the row of the meeting that was open,
    /// so the reader picks up where they left. A failed row never had a page.
    static func returnRowID(previousOpenID: String?, newOpenID: String?) -> String? {
        guard newOpenID == nil, case .meeting(let id) = route(openID: previousOpenID) else { return nil }
        return id
    }

    // MARK: Following the playhead

    /// Where a followed line lands in the page's scroll view: a little above
    /// the middle, where the eye reads, with room for the next lines below.
    static let followAnchorFraction: Double = 0.34

    /// The calm band of the viewport. While the spoken line sits inside it,
    /// the page doesn't move; once it runs below (or above) the band, the
    /// page brings it back to `followAnchorFraction`.
    static let followBandTopFraction: Double = 0.12
    static let followBandBottomFraction: Double = 0.74

    /// Whether the page must scroll to keep the spoken line readable. A line
    /// whose frame isn't known yet (not laid out) always scrolls.
    static func needsFollowScroll(lineTop: Double?, lineBottom: Double?, visibleTop: Double, visibleHeight: Double) -> Bool {
        guard let lineTop, let lineBottom, visibleHeight > 1 else { return true }
        let bandTop = visibleTop + visibleHeight * followBandTopFraction
        let bandBottom = visibleTop + visibleHeight * followBandBottomFraction
        return lineTop < bandTop || lineBottom > bandBottom
    }

    /// Up to this many lines are laid out at once, so following scrolls to
    /// exact positions. Longer transcripts lay out lazily, so a far jump lands
    /// by guessed heights and is corrected once the lines there are drawn.
    /// Keep this small. Every row is measured on the main thread, and SwiftUI
    /// walks every laid-out row when accessibility focus updates. On a CI Mac,
    /// opening 700 rows held the main thread for 4 s, and for 40 s while an
    /// assistive app read the window. Drawn lazily, both took under 0.3 s.
    nonisolated(unsafe) static var eagerLineLimit = 80

    static func laysOutEagerly(lineCount: Int) -> Bool {
        lineCount <= eagerLineLimit
    }

    /// A long jump lands at once instead of animating through rows that
    /// aren't laid out yet.
    static func scrollIsJump(from oldIndex: Int?, to newIndex: Int) -> Bool {
        guard let oldIndex else { return true }
        return abs(oldIndex - newIndex) > 6
    }

    /// The page shows the title in its fixed top bar once the big title has
    /// scrolled away.
    static let compactTitleOffset: Double = 72

    // MARK: Speaker names

    /// The speaker column fits the meeting's widest name (plus the hover
    /// chevron), so "Person 2" or a real name is never cut to "Perso…".
    /// Very long names still truncate past `maximum`.
    static func nameColumnWidth(widestName: Double, minimum: Double = 68, maximum: Double = 156) -> Double {
        guard widestName > 0 else { return minimum }
        let chevronRoom = 14.0
        return min(max((widestName + chevronRoom).rounded(.up), minimum), maximum)
    }

    // MARK: Words

    static let backTitle = "Meetings"
    static let backHelp = "Back to Meetings"
    static let speakersLabel = "Speakers"
    static let transcriptLabel = "Transcript"
    static let noSpeakersText = "No speakers in this meeting."

    /// "Monday, Nov 16 · 2:00 – 2:42 PM · 42m" under the page title.
    static func dateLine(start: Date, end: Date?, clock: MeetingsPageClock) -> String {
        let day = HomeMeetingCardPresentation.dayHeader(for: start, clock: clock)
        let range = HomeMeetingRailPresentation.timeRangeParts(start: start, end: end, clock: clock)
        return ([day, range.range] + (range.length.map { [$0] } ?? [])).joined(separator: " \u{00B7} ")
    }

    /// "Transcript · 214 lines" once the file is read.
    static func transcriptHeader(lineCount: Int?) -> String {
        guard let count = HomeMeetingCardPresentation.lineCountText(lineCount) else { return transcriptLabel }
        return "\(transcriptLabel) \u{00B7} \(count)"
    }
}
