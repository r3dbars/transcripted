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

    /// Whether the line shows: something waits, and the cards aren't already
    /// open (the card says "1 of 8" itself).
    static func showsNeedsNamingLine(meetings: Int, isReviewing: Bool) -> Bool {
        meetings > 0 && !isReviewing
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
