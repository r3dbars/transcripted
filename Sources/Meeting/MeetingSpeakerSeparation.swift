import Foundation
import TranscriptedCore

/// Chooses the speaker separation for one live meeting: the tuned settings for the
/// diarization backend this app runs, capped from the calendar invite the recording
/// started with. The invite comes from the same lookup speaker review uses for its
/// name buttons (counting every person on it, named or not), so no invite (or no
/// calendar access) simply means no cap. The call app's own roster can only lift
/// that count when the call outgrew the invite (`CallRosterCuePolicy.expectedPeople`);
/// it never sets or tightens a cap. The fingerprint merge bar comes from the active
/// voiceprint model's thresholds.
enum MeetingSpeakerSeparation {
    /// Pure decision: backend, voiceprint thresholds and invited people in, options out.
    static func options(
        backend: DiarizationBackend,
        thresholds: SpeakerEmbeddingThresholds = .weSpeaker,
        invitedPeople: Int?
    ) -> SpeakerSeparationOptions {
        SpeakerSeparationOptions.tuned(for: backend, invitedPeople: invitedPeople, thresholds: thresholds)
    }

    /// Reads the invite for `recordingStart` and returns the options for `backend`.
    static func resolve(
        backend: DiarizationBackend,
        thresholds: SpeakerEmbeddingThresholds,
        recordingStart: Date?,
        rosterCue: CallRosterCue? = nil
    ) async -> SpeakerSeparationOptions {
        var invitedPeople: Int?
        if let recordingStart {
            // Count people, not names: an invitee with only an email that
            // doesn't read as a name still talks, and a miscount of 1 would
            // fold every remote voice into one speaker.
            let count = await MeetingInviteeCalendarReader.shared.invitees(recordingStart: recordingStart)?.invitedPeople
            invitedPeople = (count ?? 0) > 0 ? count : nil
        }
        let expectedPeople = CallRosterCuePolicy.expectedPeople(invitedPeople: invitedPeople, cue: rosterCue)
        return options(backend: backend, thresholds: thresholds, invitedPeople: expectedPeople)
    }
}

/// The lineup for lineup naming: the calendar invite the recording started with
/// (same lookup speaker review uses for its name buttons), or, with no invite or no
/// calendar access, the 12 people heard most recently plus any saved person the call
/// app showed on the call. A call-app name only counts when a confirmed saved person
/// already has that exact full name, and that person's voice still has to match at
/// the recent-lineup bars (`SpeakerNamingPolicy.lineupNameKeys`).
enum MeetingCalendarNaming {
    static func lineupRequest(
        recordingStart: Date?,
        rosterCue: CallRosterCue? = nil
    ) async -> SpeakerNamingPolicy.LineupRequest {
        var names: [String] = []
        if let recordingStart {
            names = await MeetingInviteeCalendarReader.shared.invitees(recordingStart: recordingStart)?.names ?? []
        }
        return SpeakerNamingPolicy.LineupRequest(
            invitedNames: names,
            observedNames: rosterCue?.names ?? [],
            recentPeopleLimit: 12
        )
    }
}
