// SpeakerLibraryEditTelemetry.swift
// `speaker_library_edited`: one anonymous event per saved fix to the speaker
// library after the meeting's review, so the field shows how often people
// correct names later. Sent only after the edit saved. Before this event the
// Speakers page reported none of these edits, and the meeting card only sent
// `settings_action_clicked` (`rename_meeting_speaker` / `name_meeting_speakers`)
// on the click, before the save, without saying what kind of fix it was.
//
// Payload: `edit_kind`, `surface`, `was_auto_labeled`. Never names, ids or
// counts of anything identifying. Answers inside a "Who spoke?" review are
// not library edits; `meeting_speaker_scorecard` covers them.

import Foundation

enum SpeakerLibraryEditTelemetry {
    static let eventName = "speaker_library_edited"

    enum Kind: String, CaseIterable, Sendable {
        /// A saved person's name changed in the directory, or a meeting's
        /// voice relabelled in place.
        case renamePerson = "rename_person"
        /// Two saved people merged into one in the directory.
        case mergePeople = "merge_people"
        /// The directory's "Undo merge".
        case unmergePeople = "unmerge_people"
        /// A person (or an unnamed voice) deleted from the directory.
        case deletePerson = "delete_person"
        /// A voice in a past meeting moved to another person or a new name.
        case reassignVoice = "reassign_voice"
        /// A voice in a past meeting moved to You.
        case markAsMe = "mark_as_me"
        /// Reserved: no surface outside a review offers "Not a person" today.
        case notAPerson = "not_a_person"
    }

    enum Surface: String, Sendable {
        /// Settings › Speakers, the People directory.
        case speakersPage = "speakers_page"
        /// A meeting's transcript: the quick fix and its "Who spoke?" card.
        case meetingCard = "meeting_card"
    }

    /// A voice the meeting's transcript says was named silently (`source: db`).
    struct AutoLabeledVoice: Equatable, Sendable {
        let profileID: UUID
        /// "mic" or "system"; nil for an older transcript without a channel.
        let channel: String?
    }

    static func properties(kind: Kind, surface: Surface, wasAutoLabeled: Bool?) -> [String: String] {
        [
            "edit_kind": kind.rawValue,
            "surface": surface.rawValue,
            "was_auto_labeled": wasAutoLabeled.map { $0 ? "true" : "false" } ?? "unknown",
        ]
    }

    /// A meeting-card fix: "You" is `mark_as_me`; moving the voice to another
    /// saved person is `reassign_voice`; a new label in place (no target
    /// person) is `rename_person`. A target this same save created (an
    /// unlinked voice enrolled as a new person for its new label) is no target.
    static func meetingCardKind(newName: String, targetProfileID: UUID?, createdBySave: Set<UUID> = []) -> Kind {
        if SpeakerNameSelectionPolicy.isOwnerLabel(newName) { return .markAsMe }
        guard let targetProfileID, !createdBySave.contains(targetProfileID) else { return .renamePerson }
        return .reassignVoice
    }

    /// Whether the voice a meeting-card fix moved had been named silently.
    /// A voice with no saved profile never was.
    static func wasAutoLabeled(profileID: UUID?, channel: String?, autoLabeled: [AutoLabeledVoice]) -> Bool {
        guard let profileID else { return false }
        return autoLabeled.contains { voice in
            voice.profileID == profileID && (channel == nil || voice.channel == nil || voice.channel == channel)
        }
    }

    static func track(
        _ kind: Kind,
        surface: Surface,
        wasAutoLabeled: Bool?,
        track: ((String, [String: String]) -> Void)? = nil
    ) {
        let props = properties(kind: kind, surface: surface, wasAutoLabeled: wasAutoLabeled)
        guard let track else {
            AnalyticsReporter.track("speaker_library_edited", properties: props)
            return
        }
        track(eventName, props)
    }
}
