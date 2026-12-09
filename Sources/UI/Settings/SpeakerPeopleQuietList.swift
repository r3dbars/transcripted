// SpeakerPeopleQuietList.swift
// The words on Settings › Speakers' "one quiet list": the single line above
// the list ("8 meetings have voices to name", with Start), and the quiet line
// under each person ("12 meetings", "12 meetings · same as Mark?",
// "3 meetings · still learning"). Foundation-only so the fast tests can
// compile it; the views are SpeakerPeopleSettingsSection.swift and
// SpeakerPeoplePersonRow.swift.

import Foundation

enum SpeakerPeopleQuietList {
    /// The button on the needs-naming line. It opens the "Who spoke?" cards.
    static let startTitle = "Start"
    static let startHelp = "Name the voices in these meetings, one meeting at a time."

    /// "8 meetings have voices to name", or nil when nothing waits so the
    /// line is hidden. `meetings` is how many saved meetings still have a
    /// "Who spoke?" card (not how many voices).
    static func needsNamingLine(meetings: Int) -> String? {
        guard meetings > 0 else { return nil }
        return meetings == 1
            ? "1 meeting has voices to name"
            : "\(meetings) meetings have voices to name"
    }

    /// The quiet button above open cards that closes them again.
    static let closeTitle = "Close"
    static let closeHelp = "Close the cards. Answers on an unfinished card aren\u{2019}t saved."

    /// Whether the line shows: something waits, and the stack isn't showing
    /// anything (an open card says "1 of 8" itself; a save error, a finished
    /// card or a meeting asked for from Meetings stands in its place).
    static func showsNeedsNamingLine(meetings: Int, cardsShown: Bool) -> Bool {
        meetings > 0 && !cardsShown
    }

    /// Whether the voices on the queue's top card (and a card just finished)
    /// are left out of the list: only while that card is actually drawn.
    /// Closed cards hide nothing, and a transcript card (one meeting asked
    /// for from Meetings) replaces the queue's card, so it hides nothing too.
    static func hidesTopCardVoices(cardsShown: Bool, hasTranscriptCard: Bool) -> Bool {
        cardsShown && !hasTranscriptCard
    }

    /// Whether a "Who spoke?" request from Meetings or Home opens the queue.
    /// Home's attention row (no meeting) opens it when anything waits; a
    /// meeting opens it only when that meeting has a queued card. A meeting
    /// with nothing queued shows just its own transcript card, never the
    /// whole queue.
    static func requestOpensQueue(forMeeting: Bool, meetingHasQueuedCard: Bool, meetingsWaiting: Int) -> Bool {
        guard meetingsWaiting > 0 else { return false }
        return !forMeeting || meetingHasQueuedCard
    }

    /// Named people first, then unnamed voices, each group keeping the order
    /// it came in (the view model's: needs a look first, then most meetings).
    static func namedFirst<Item>(_ items: [Item], isNamed: (Item) -> Bool) -> [Item] {
        var named: [Item] = []
        var unnamed: [Item] = []
        for item in items {
            if isNamed(item) { named.append(item) } else { unnamed.append(item) }
        }
        return named + unnamed
    }

    /// Whether a row's actions (Play, Name, •••) are drawn: on hover, while
    /// keyboard focus is anywhere in the row, while it's open, or while its
    /// sample plays. Hidden actions take no clicks either.
    static func showsRowActions(isHovering: Bool, hasKeyboardFocus: Bool, isExpanded: Bool, isPlaying: Bool) -> Bool {
        isHovering || hasKeyboardFocus || isExpanded || isPlaying
    }

    /// What VoiceOver hears after a row's name: its status ("Check name",
    /// "Waiting in review"), then how far they are from being named on their
    /// own. Nil when there's nothing to say.
    static func rowAccessibilityHint(statusNote: String?, standingExplanation: String?) -> String? {
        let parts = [statusNote, standingExplanation].compactMap { part -> String? in
            guard let trimmed = part?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
            return trimmed
        }
        return parts.isEmpty ? nil : parts.joined(separator: ". ")
    }

    /// A row's named VoiceOver actions, in menu order, so the hover-only
    /// buttons and every ••• item are reachable without a pointer.
    enum RowAction: Equatable {
        case playSample, stopSample, name, rename, merge, undoMerge, delete

        var title: String {
            switch self {
            case .playSample: return "Play sample"
            case .stopSample: return "Stop sample"
            case .name: return "Name"
            case .rename: return "Rename"
            case .merge: return "Merge into…"
            case .undoMerge: return "Undo merge"
            case .delete: return "Delete"
            }
        }
    }

    static func rowActions(hasClip: Bool, isPlaying: Bool, isNamed: Bool, hasMergeTargets: Bool, canUndoMerge: Bool) -> [RowAction] {
        var actions: [RowAction] = []
        if hasClip { actions.append(isPlaying ? .stopSample : .playSample) }
        actions.append(isNamed ? .rename : .name)
        if hasMergeTargets { actions.append(.merge) }
        if canUndoMerge { actions.append(.undoMerge) }
        actions.append(.delete)
        return actions
    }

    /// Whether the "Who spoke?" cards are open, for one visit to the page.
    /// Start opens them; Close, answering the last meeting, or closing a
    /// meeting asked for from Meetings shuts them. The page draws the cards
    /// while this is open or while something on them is live
    /// (`showsReviewCards`).
    struct ReviewCards: Equatable {
        private(set) var isOpen = false

        init(isOpen: Bool = false) { self.isOpen = isOpen }

        /// A fresh visit starts closed unless Meetings or Home asked for the
        /// queue and something is in it.
        mutating func pageAppeared(openRequested: Bool, meetingsWaiting: Int) {
            isOpen = openRequested && meetingsWaiting > 0
        }

        /// Start, or a request that comes in while the page shows.
        mutating func open(meetingsWaiting: Int) {
            if meetingsWaiting > 0 { isOpen = true }
        }

        mutating func close() { isOpen = false }

        /// A meeting answered, skipped or restored, or a finished card saved.
        mutating func stackChanged(meetingsLeft: Int, hasFinishedCard: Bool) {
            isOpen = SpeakerPeopleQuietList.keepsReviewing(
                isReviewing: isOpen, meetingsLeft: meetingsLeft, hasFinishedCard: hasFinishedCard
            )
        }

        /// The one meeting asked for from Meetings closed (Done or Later):
        /// the queue doesn't take its place.
        mutating func transcriptCardClosed() { isOpen = false }
    }

    /// Whether the "Who spoke?" cards are drawn. They open on Start, and stay
    /// while something on them is still live: a finished card with Undo up, a
    /// save error, or a meeting asked for from Meetings.
    static func showsReviewCards(
        isReviewing: Bool,
        hasFinishedCard: Bool,
        hasSaveError: Bool,
        hasTranscriptCard: Bool
    ) -> Bool {
        isReviewing || hasFinishedCard || hasSaveError || hasTranscriptCard
    }

    /// The cards close on their own once the last meeting is answered.
    static func keepsReviewing(isReviewing: Bool, meetingsLeft: Int, hasFinishedCard: Bool) -> Bool {
        isReviewing && (meetingsLeft > 0 || hasFinishedCard)
    }

    /// The line under a person's name. One quiet extra at most: a likely
    /// duplicate wins over "still learning", since it asks for a decision.
    /// `sameAsName` is the other person's name when the duplicate check found
    /// one (nil name with `hasLikelyDuplicate` says "another voice").
    static func subtitle(
        meetings: Int,
        hasLikelyDuplicate: Bool,
        sameAsName: String?,
        isStillLearning: Bool
    ) -> String {
        let count = meetingsText(meetings)
        if hasLikelyDuplicate {
            return "\(count) \u{00B7} \(sameAsPhrase(for: sameAsName))"
        }
        if isStillLearning {
            return "\(count) \u{00B7} still learning"
        }
        return count
    }

    /// "12 meetings", "1 meeting".
    static func meetingsText(_ meetings: Int) -> String {
        meetings == 1 ? "1 meeting" : "\(max(0, meetings)) meetings"
    }

    /// "same as Mark?", first name only; an unnamed match is "another voice".
    static func sameAsPhrase(for name: String?) -> String {
        let first = name?.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace }).first.map(String.init)
        guard let first, !first.isEmpty else { return "same as another voice?" }
        return "same as \(first)?"
    }
}
