// NotchIslandSpeakerReviewView+Analytics.swift
// The review's anonymous analytics, surface "speaker_review_island":
// `meeting_speaker_review_shown` / `_submitted`, one
// `meeting_speaker_match_reviewed` per verdict, and one
// `meeting_speaker_scorecard` per finished review (also from the Speakers
// page's meeting cards, surface "speaker_review_page"). The scorecard and each
// verdict's `resolved_as` / `target_was_top_match` come from
// `SpeakerReviewScorecard` (Sources/Meeting), fed plain values. Enums and
// counts only: no names, ids or text leave the review.

import AppKit
import TranscriptedCore

@available(macOS 14.0, *)
extension NotchIslandSpeakerReviewView {
    static let surface = SpeakerReviewScorecard.Surface.island.rawValue

    func trackShown() {
        AnalyticsReporter.track("meeting_speaker_review_shown", properties: analyticsProperties())
    }

    func trackSubmitted(completionKind: String, updates: [SpeakerReviewUpdate]) {
        var properties = analyticsProperties()
        properties["completion_kind"] = completionKind
        properties["result"] = updates.isEmpty ? "no_updates" : "updates_submitted"
        properties["updates_submitted_bucket"] = AnalyticsReporter.countBucket(updates.count)
        AnalyticsReporter.track("meeting_speaker_review_submitted", properties: properties)
        trackMatchOutcomes(updates)
    }

    func analyticsProperties() -> [String: String] {
        let mic = input.speakers.filter { $0.channel == .mic }.count
        let system = input.speakers.count - mic
        let needsNaming = input.speakers.contains { $0.needsNaming }
        let needsConfirmation = input.speakers.contains { $0.needsConfirmation }
        let reason: String
        switch (needsNaming, needsConfirmation) {
        case (true, true): reason = "mixed"
        case (true, false): reason = "needs_naming"
        case (false, true): reason = "needs_confirmation"
        case (false, false): reason = "unknown"
        }
        return [
            "known_people_bucket": AnalyticsReporter.countBucket(input.knownPeople.count),
            "local_voice_bucket": AnalyticsReporter.countBucket(mic),
            // Live rows carry the matched name, not `suggestedProfileId`.
            "match_suggestion_bucket": AnalyticsReporter.countBucket(input.speakers.filter {
                SpeakerReviewScorecard.hasSuggestion(suggestedProfileId: $0.suggestedProfileId, currentName: $0.currentName)
            }.count),
            "remote_voice_bucket": AnalyticsReporter.countBucket(system),
            "review_item_bucket": AnalyticsReporter.countBucket(input.speakers.count),
            "review_reason": reason,
            "surface": Self.surface,
        ]
    }

    /// One bucketed event per verdict, joining the matcher's confidence to
    /// the answer, exactly as the review window reports it.
    func trackMatchOutcomes(_ updates: [SpeakerReviewUpdate]) {
        // Recognized voices too, so a "Not Taylor?" correction reports the
        // match it overrode instead of an empty bucket.
        let key: (SpeakerNamingEntry) -> String = { $0.channel.speakerKey(diarizerSpeakerId: $0.diarizerSpeakerId) }
        let entriesByKey = NotchIslandSpeakerReviewPolicy.entriesByKey(asked: input.speakers, recognized: input.recognizedSpeakers, key: key)
        // Named silently: a correction on one of these is a wrong silent name.
        let autoKeys = NotchIslandSpeakerReviewPolicy.autoRecognizedKeys(asked: input.speakers, recognized: input.recognizedSpeakers, key: key)
        let resolutions = SpeakerReviewScorecard.resolutions(meeting: scorecardMeeting(expectedPeople: invitedPeople), updates: updates)
        for update in updates {
            guard let kind = SpeakerReviewBridge.matchOutcome(for: update) else { continue }
            let updateKey = update.channel.speakerKey(diarizerSpeakerId: update.diarizerSpeakerId)
            let entry = entriesByKey[updateKey]
            AnalyticsReporter.track(
                "meeting_speaker_match_reviewed",
                properties: [
                    "auto_recognized": NotchIslandSpeakerReviewPolicy.autoRecognizedProperty(updateKey: updateKey, autoRecognizedKeys: autoKeys),
                    "review_action": kind,
                    "similarity_bucket": SpeakerRecognitionTelemetry.similarityBucket(entry?.matchSimilarity),
                    "margin_bucket": SpeakerRecognitionTelemetry.marginBucket(
                        similarity: entry?.matchSimilarity,
                        secondSimilarity: entry?.matchSecondSimilarity
                    ),
                    "call_count_bucket": AnalyticsReporter.countBucket(entry?.callCount ?? 0),
                    "channel": update.channel.rawValue,
                    "had_suggestion": entry?.currentName != nil ? "true" : "false",
                    "resolved_as": resolutions[updateKey]?.resolvedAs.rawValue ?? "unknown",
                    "target_was_top_match": resolutions[updateKey]?.targetWasTopMatch ?? "unknown",
                    "top_match_strength": resolutions[updateKey]?.topMatchStrength ?? "unknown",
                    "surface": Self.surface,
                ]
            )
        }
    }

    // MARK: Scorecard

    private func scorecardVoice(
        _ entry: SpeakerNamingEntry,
        role: SpeakerReviewScorecard.Role,
        profileID: UUID? = nil
    ) -> SpeakerReviewScorecard.Voice {
        SpeakerReviewScorecard.voice(
            key: entry.channel.speakerKey(diarizerSpeakerId: entry.diarizerSpeakerId),
            profileID: profileID ?? entry.id,
            channel: SpeakerReviewBridge.channel(entry.channel),
            role: role,
            suggestedProfileId: entry.suggestedProfileId,
            currentName: entry.currentName,
            topNamedProfileId: entry.topNamedProfileId,
            topNamedSimilarity: entry.topNamedSimilarity,
            hasEmbedding: !(entry.sessionEmbedding ?? []).isEmpty,
            carriesMatcherRanking: input.carriesMatcherRanking
        )
    }

    /// This review as the scorecard sees it. The island lists every voice
    /// named silently with its profile (`Input.silentVoices`); a page card
    /// adds the saved meeting's other rows (`Input.meetingRows`). Anything
    /// it can't place makes the scorecard `partial`.
    func scorecardMeeting(expectedPeople: Int?) -> SpeakerReviewScorecard.Meeting {
        let owners = Set(knownPeople.filter { SpeakerNameSelectionPolicy.isOwnerLabel($0.displayName) }.map(\.id))
        let saved = Set(knownPeople.map(\.id))
        let asked = input.speakers.map { scorecardVoice($0, role: .asked) }
        if input.scorecardSurface == .page {
            return SpeakerReviewScorecard.pageMeeting(
                asked: asked, rows: input.meetingRows, savedPeople: saved,
                ownerProfileIDs: owners, expectedPeople: expectedPeople,
                survivors: input.profileSurvivors, existingProfiles: input.existingProfiles
            )
        }
        var voices = asked
        var keys = Set(asked.map(\.key))
        // Core follows the silently-named list's ids to the merge survivor; a
        // recognised row built before the after-meeting merge may still carry
        // the absorbed id, so it takes the list's id for the same voice.
        let currentIDs = Dictionary(
            input.silentVoices.compactMap { voice in voice.profileID.map { (voice.key, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        for entry in input.recognizedSpeakers {
            let key = entry.channel.speakerKey(diarizerSpeakerId: entry.diarizerSpeakerId)
            let voice = scorecardVoice(entry, role: .autoNamed, profileID: currentIDs[key])
            if keys.insert(voice.key).inserted { voices.append(voice) }
        }
        for voice in input.silentVoices where keys.insert(voice.key).inserted {
            voices.append(voice)
        }
        let scope = SpeakerReviewScorecard.islandScope(
            silentVoices: input.silentVoices.count,
            recognizedNames: input.recognizedSpeakerNames.count,
            recognizedRows: input.recognizedSpeakers.count
        )
        return SpeakerReviewScorecard.Meeting(
            voices: voices, savedPeople: saved, ownerProfileIDs: owners,
            expectedPeople: expectedPeople, scope: scope
        )
    }

    /// The island sends `meeting_speaker_scorecard` once, when the review finishes.
    func sendScorecard(updates: [SpeakerReviewUpdate], end: SpeakerReviewScorecard.End) {
        guard let surface = input.scorecardSurface, !scorecardSent else { return }
        scorecardSent = true
        SpeakerReviewScorecard.track(
            meeting: scorecardMeeting(expectedPeople: invitedPeople), updates: updates, surface: surface, end: end
        )
    }

    /// A page card's scorecard, to send once its answers are saved (after
    /// Undo has run out, or at once for Skip). Built from the answers now;
    /// the invite count is read when it sends. Undo drops it with the save,
    /// so only the answers that were saved are reported. Nothing latches on
    /// the view: a card that comes back (nothing saved, or Undo) reports its
    /// next real save. A Done with no answers saves nothing and leaves the
    /// card queued, so it reports nothing (`pageReportSends`).
    func scorecardReport(
        updates: [SpeakerReviewUpdate],
        end: SpeakerReviewScorecard.End,
        expectedPeople: @escaping @MainActor () -> Int?
    ) -> (@MainActor () -> Void)? {
        guard let surface = input.scorecardSurface,
              SpeakerReviewScorecard.pageReportSends(end: end, answers: updates.count) else { return nil }
        let meeting = scorecardMeeting(expectedPeople: nil)
        return {
            var withInvite = meeting
            withInvite.expectedPeople = expectedPeople()
            SpeakerReviewScorecard.track(meeting: withInvite, updates: updates, surface: surface, end: end)
        }
    }

    /// The island took this review away before it finished (a newer review
    /// replaced it, or Core cleared it). Nothing was saved. A deleted
    /// recording sends nothing (`recordingDeleted`).
    func reportDismissedIfUnfinished() {
        guard SpeakerReviewScorecard.sendsOnDismissal(
            isFinished: isFinished, recordingDeleted: recordingDeleted, alreadySent: scorecardSent
        ) else { return }
        sendScorecard(updates: [], end: .dismissed)
    }
}
