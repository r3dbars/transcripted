// MeetingPagePresentation.swift
// Rules for a saved meeting's full page inside Meetings (a prototype for the
// owner to judge): which page the Meetings tab shows for the shell's one open
// slot, which meeting the page draws while a rename settles, where Back
// lands in the list, when the transcript follows the playhead, and the
// page's words. Foundation-pure, so the fast tests check it directly.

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

    /// How long the transcript stops following after the reader scrolls.
    static let readerScrollGraceSeconds: TimeInterval = 6

    /// The page's one scroll view follows the spoken line only while the
    /// reader isn't scrolling and hasn't just scrolled away to read.
    static func followsPlayhead(isReaderScrolling: Bool, pausedUntil: Date, now: Date) -> Bool {
        !isReaderScrolling && now >= pausedUntil
    }

    /// A long jump lands at once instead of animating through rows that
    /// aren't laid out yet.
    static func scrollIsJump(from oldIndex: Int?, to newIndex: Int) -> Bool {
        guard let oldIndex else { return true }
        return abs(oldIndex - newIndex) > 6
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
