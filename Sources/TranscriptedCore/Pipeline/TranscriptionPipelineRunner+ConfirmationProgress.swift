import Foundation

// MARK: - Review rows: progress toward silent naming

extension TranscriptionTaskManager {

    /// Snapshot eligibility for both asked rows and saved-person suggestions.
    /// Imports supply their content identity before the transcript alias commits.
    nonisolated static func confirmationEligibility(profiles: [SpeakerProfile], store: any SpeakerStore, transcriptId: UUID, meetingId: UUID?) throws -> [UUID: Bool] {
        var result: [UUID: Bool] = [:]
        for profile in profiles {
            result[profile.id] = try store.confirmationWouldIncreaseCount(profileId: profile.id, transcriptId: transcriptId, meetingId: meetingId)
        }
        return result
    }

    /// Eligibility for a review queued after the transcript is saved. It only
    /// feeds the review's progress dial, so a speaker-store read error is
    /// logged and nobody earns a confirmation from this review, instead of
    /// failing a meeting that is already on disk.
    nonisolated static func confirmationEligibilityAfterSave(profiles: [SpeakerProfile], store: any SpeakerStore, transcriptId: UUID, meetingId: UUID?) -> [UUID: Bool] {
        do {
            if let database = store as? SpeakerDatabase {
                // One indexed lookup instead of a query per profile.
                let confirmedIds = try database.confirmedProfileIds(forTranscriptId: transcriptId, meetingId: meetingId)
                return Dictionary(
                    profiles.map { ($0.id, !confirmedIds.contains($0.id)) },
                    uniquingKeysWith: { first, _ in first }
                )
            }
            return try confirmationEligibility(profiles: profiles, store: store, transcriptId: transcriptId, meetingId: meetingId)
        } catch {
            AppLogger.pipeline.warning("Speaker confirmation read failed after save; review rows earn no confirmation", [
                "error_type": String(describing: type(of: error))
            ])
            return [:]
        }
    }

    /// Adds `confirmationProgress` to every review row about a saved, named
    /// person, so the review can show their New / Learning / Auto dial: asked
    /// rows ("Is this …?") and, with `recognized`, rows Transcripted named on its
    /// own. The count is the person's distinct confirmed meetings before this
    /// review; the bar is the one this meeting's auto-accept gate used for them:
    /// the lower lineup bar when their name is on a live meeting's lineup, else
    /// `SpeakerNamingPolicy.requiredConfirmedMeetings` (imports never have a
    /// lineup). `trusted` is the profile's lifeline health. Rows that ask for a
    /// name get no progress.
    nonisolated static func withConfirmationProgress(
        _ entries: [SpeakerNamingEntry],
        recognized: Bool = false,
        profile: (UUID) -> SpeakerProfile?,
        trusted: (SpeakerProfile) -> Bool = { _ in true },
        earnsConfirmation: (UUID) -> Bool = { _ in true },
        invited invitedNameKeys: Set<String>,
        fromInvite lineupIsFromInvite: Bool,
        thresholds: SpeakerEmbeddingThresholds
    ) -> [SpeakerNamingEntry] {
        entries.map { entry in
            var entry = entry
            entry.confirmationProgress = nil
            let name = entry.currentName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard entry.needsConfirmation || recognized, !name.isEmpty, let saved = profile(entry.id) else { return entry }
            let required = SpeakerNamingPolicy.inviteeBars(
                for: saved,
                invitedNameKeys: invitedNameKeys,
                lineupIsFromInvite: lineupIsFromInvite,
                thresholds: thresholds
            )?.requiredConfirmedMeetings ?? SpeakerNamingPolicy.requiredConfirmedMeetings
            guard required > 0 else { return entry }
            entry.confirmationProgress = SpeakerNamingConfirmationProgress(
                confirmedMeetings: max(0, saved.confirmedMeetingCount),
                requiredMeetings: required,
                isTrusted: trusted(saved), earnsConfirmation: earnsConfirmation(saved.id)
            )
            return entry
        }
    }
}
