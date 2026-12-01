import Combine
import Foundation
import TranscriptedCore

/// Meeting owns speaker persistence; Settings supplies plain review rows.
final class SpeakerSettingsStore: Sendable {
    struct ReviewRow: Sendable {
        let transcriptURL: URL
        let transcriptId: UUID?
        let diarizerSpeakerId: String
        let channel: UtteranceChannel
    }
    struct MergeRecord: Identifiable, Sendable {
        let id: UUID
        let sourceId: UUID
        let targetId: UUID
        let sourceName: String?
        let targetName: String?
        let kind: String
        let mergedAt: Date
        let isUndone: Bool
    }
    private let speakerDatabase: SpeakerDatabase
    private let transcriptDirectory: URL
    private let preferredClipsDirectory: URL
    static var defaultTranscriptDirectory: URL { TranscriptSaver.defaultSaveDirectory }
    static var defaultLegacyClipsDirectory: URL { CoreStoragePaths.default.speakerClips }
    private let legacyClipsDirectory: URL
    init(
        speakerDatabase: SpeakerDatabase, transcriptDirectory: URL = TranscriptSaver.defaultSaveDirectory,
        preferredClipsDirectory: URL, legacyClipsDirectory: URL = CoreStoragePaths.default.speakerClips
    ) {
        self.speakerDatabase = speakerDatabase
        self.transcriptDirectory = transcriptDirectory
        self.preferredClipsDirectory = preferredClipsDirectory
        self.legacyClipsDirectory = legacyClipsDirectory
    }
    func configured(transcriptDirectory: URL, preferredClipsDirectory: URL, legacyClipsDirectory: URL) -> SpeakerSettingsStore {
        SpeakerSettingsStore(speakerDatabase: speakerDatabase, transcriptDirectory: transcriptDirectory,
            preferredClipsDirectory: preferredClipsDirectory, legacyClipsDirectory: legacyClipsDirectory)
    }

    /// How far each named person is toward a full voice print. One short indexed
    /// outcome read per person, so call it off the main actor (the Speakers
    /// snapshot queue does).
    func namingStandings(for profiles: [SpeakerProfile]) -> [UUID: SpeakerNamingStanding] {
        var standings: [UUID: SpeakerNamingStanding] = [:]
        for profile in profiles where profile.displayName?.isEmpty == false {
            let recent = speakerDatabase.recentMatchOutcomes(
                profileId: profile.id, limit: SpeakerProfileHealth.recentOutcomeWindow
            ).map(\.kind)
            standings[profile.id] = SpeakerNamingStanding.of(profile, recentOutcomes: recent)
        }
        return standings
    }

    /// Event properties for silently named voices the user just moved to
    /// someone else. Read before the correction runs, so the auto-accept rows
    /// still belong to the profiles the transcript named. Off the main actor.
    func silentNameCorrectionProperties(
        transcriptId: UUID?, voices: [SpeakerSilentNameCorrectionTelemetry.Voice]
    ) -> [[String: String]] {
        let outcomes = transcriptId.map { speakerDatabase.matchOutcomes(transcriptId: $0) } ?? []
        return voices.map { voice in
            SpeakerSilentNameCorrectionTelemetry.properties(
                for: voice,
                outcome: SpeakerSilentNameCorrectionTelemetry.autoAcceptedOutcome(for: voice, in: outcomes)
            )
        }
    }

    /// Today's `speaker_library_snapshot` (SpeakerLibrarySnapshotTelemetry):
    /// wait when the database didn't open, skip the day for an empty library.
    /// One profile read, then one short outcome read only per person who
    /// could be named silently. Off the main actor.
    func librarySnapshot() -> SpeakerLibrarySnapshotTelemetry.Outcome {
        guard speakerDatabase.isReadable else { return .notReady }
        return SpeakerLibrarySnapshotTelemetry.outcome(readable: true, properties: librarySnapshotProperties())
    }

    private func librarySnapshotProperties() -> [String: String]? {
        let profiles = speakerDatabase.allSpeakers()
        let people = profiles.map { profile in
            SpeakerLibrarySnapshotTelemetry.Person(
                named: !(profile.displayName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true),
                disputed: profile.disputeCount > 0,
                confirmedMeetings: profile.confirmedMeetingCount,
                meetingsHeard: profile.callCount,
                voiceprint: profile.embedding
            )
        }
        return SpeakerLibrarySnapshotTelemetry.properties(
            people: people,
            bar: speakerDatabase.thresholds.autoAcceptSimilarity,
            model: SpeakerLibrarySnapshotTelemetry.modelValue(speakerDatabase.voiceprintModel)
        ) { index in
            let profile = profiles[index]
            return SpeakerNamingPolicy.isAutoRecognizable(
                profile: profile,
                recentOutcomes: speakerDatabase.recentMatchOutcomes(
                    profileId: profile.id, limit: SpeakerProfileHealth.recentOutcomeWindow
                ).map(\.kind)
            )
        }
    }
    /// Where each of `ids` went through merge history (absorbed -> the profile
    /// that holds it now), for ids that were merged away. At most 500 ids.
    func mergeSurvivors(of ids: Set<UUID>) -> [UUID: UUID] {
        var survivors: [UUID: UUID] = [:]
        for id in ids.prefix(500) {
            var current = id
            var seen: Set<UUID> = [id]
            while let next = speakerDatabase.mergeSurvivorId(of: current), seen.insert(next).inserted { current = next }
            if current != id { survivors[id] = current }
        }
        return survivors
    }
    func getSpeaker(id: UUID) -> SpeakerProfile? { speakerDatabase.getSpeaker(id: id) }
    func allSpeakers() -> [SpeakerProfile] { speakerDatabase.allSpeakers() }
    func deleteSpeaker(id: UUID) { speakerDatabase.deleteSpeaker(id: id) }
    func unmergeMostRecent(forTargetId id: UUID) -> Bool { speakerDatabase.unmergeMostRecent(forTargetId: id) }
    func undoableMerge(forTargetId id: UUID) -> MergeRecord? {
        speakerDatabase.undoableMerge(forTargetId: id).map {
            MergeRecord(
                id: $0.id, sourceId: $0.sourceId, targetId: $0.targetId,
                sourceName: $0.sourceName, targetName: $0.targetName, kind: $0.kind,
                mergedAt: $0.mergedAt, isUndone: $0.isUndone)
        }
    }
    func nameReviewedVoice(speakerId: UUID, trimmed: String, matchingReviewItems: [ReviewRow]) -> Bool {
        let allTranscriptUpdatesSucceeded: Bool
        do {
            allTranscriptUpdatesSucceeded = try TranscriptSaver.updateDeferredSpeakerNames(
                matchingReviewItems.map { reviewItem in
                    TranscriptSaver.DeferredSpeakerNameUpdate(
                        transcriptURL: reviewItem.transcriptURL,
                        dbId: speakerId,
                        diarizerSpeakerId: reviewItem.diarizerSpeakerId,
                        channel: reviewItem.channel
                    )
                },
                newName: trimmed,
                persistIdentity: { [speakerDatabase] in
                    try speakerDatabase.performMutationBatch {
                        try speakerDatabase.requireDisplayNameUpdate(
                            id: speakerId,
                            name: trimmed,
                            source: NameSource.userManual
                        )
                        speakerDatabase.resetDisputeCount(id: speakerId)
                        try speakerDatabase.recordUserConfirmations(
                            matchingReviewItems.compactMap { reviewItem in
                                reviewItem.transcriptId.map {
                                    SpeakerUserConfirmation(
                                        profileId: speakerId,
                                        transcriptId: $0,
                                        kind: .named
                                    )
                                }
                            }
                        )
                    }
                }
            )
        } catch {
            AppLogger.speakers.error(
                "Deferred speaker rename transaction failed",
                [
                    "profileId": speakerId.uuidString,
                    "error": error.localizedDescription,
                ])
            allTranscriptUpdatesSucceeded = false
        }
        return allTranscriptUpdatesSucceeded
    }

    func mergeReviewedVoice(sourceId: UUID, targetId: UUID, rows: [ReviewRow], confirmedTranscriptIds: [UUID]) -> Bool {
        let reviewedRows = rows.map {
            TranscriptSaver.DeferredSpeakerNameUpdate(
                transcriptURL: $0.transcriptURL, dbId: sourceId,
                diarizerSpeakerId: $0.diarizerSpeakerId, channel: $0.channel)
        }

        let transfer = transferClipOnMerge(from: sourceId, to: targetId)
        guard transfer.succeeded else { return false }

        var didMerge = false
        do {
            let outcome = try SpeakerIdentityMutationService.apply(
                .mergeReviewedVoice(
                    sourceId: sourceId,
                    targetId: targetId,
                    reviewedRows: reviewedRows,
                    confirmedTranscriptIds: confirmedTranscriptIds
                ),
                speakerDB: speakerDatabase,
                directory: transcriptDirectory,
                clipSideEffects: SpeakerIdentityMutationService.ClipSideEffects(
                    onMergeCommitted: { [preferredClipsDirectory, legacyClipsDirectory] sourceId, _ in
                        SpeakerClipLibrary.deleteClips(
                            for: sourceId,
                            preferredClipsDirectory: preferredClipsDirectory,
                            legacyClipsDirectory: legacyClipsDirectory
                        )
                    }
                )
            )
            if !outcome.succeeded {
                AppLogger.speakers.error(
                    "Queued voice merge into saved person failed",
                    [
                        "sourceId": sourceId.uuidString,
                        "targetId": targetId.uuidString,
                    ])
            }
            didMerge = outcome.succeeded
        } catch {
            Self.reportMutationFailure(error, engine: "speakers", profileId: sourceId)
        }
        return finishMerge(
            targetId: targetId,
            copiedWavSHA256: transfer.copiedWavSHA256,
            didMerge: didMerge
        )
    }

    func rename(profileId: UUID, trimmed: String) -> Bool {
        var didRename = false
        // Routed through the canonical mutation service (audit 2026-08-04): this used
        // to write the DB first and best-effort-scan transcripts second with no
        // rollback, so a transcript write failure left the DB and saved transcripts
        // disagreeing about the speaker's name. The service snapshots and rewrites
        // transcripts first and only commits the DB change once every rewrite has
        // succeeded, rolling transcripts back if the DB transaction itself fails.
        do {
            let outcome = try SpeakerIdentityMutationService.apply(
                .rename(profileId: profileId, newName: trimmed),
                speakerDB: speakerDatabase,
                directory: transcriptDirectory
            )
            didRename = outcome.succeeded
            if !outcome.succeeded {
                AppLogger.speakers.error("Manual speaker rename failed", ["profileId": profileId.uuidString])
            }
        } catch {
            Self.reportMutationFailure(error, engine: "speakers", profileId: profileId)
        }
        return didRename
    }

    func merge(sourceId: UUID, targetId: UUID) -> Bool {
        // Routed through the canonical mutation service (audit 2026-08-04), replacing
        // SpeakerProfileMergeSideEffectCoordinator (DB + clips only, no transcript
        // rollback) plus a separate un-rolled-back TranscriptSaver.retroactivelyMergeSpeaker
        // scan. The service snapshots and rewrites transcripts first, commits the DB
        // merge inside a real transaction, rolls transcripts back if that transaction
        // throws, and only then deletes the source clip. The clip copy runs first so a
        // failed copy never orphans the source under a deleted profile. A
        // failed people merge then deletes the copied target clip only if
        // that wav still hashes to the bytes that were copied. Same-id merges
        // are rejected by the service itself now (MutationError.sameSourceAndTarget), so
        // the caller's `source.id != target.id` guard in SpeakerPeopleSettingsViewModel is
        // defense in depth, not the only guard.
        let transfer = transferClipOnMerge(from: sourceId, to: targetId)
        guard transfer.succeeded else { return false }

        var didMerge = false
        do {
            let outcome = try SpeakerIdentityMutationService.apply(
                .merge(sourceId: sourceId, targetId: targetId),
                speakerDB: speakerDatabase,
                directory: transcriptDirectory,
                clipSideEffects: SpeakerIdentityMutationService.ClipSideEffects(
                    onMergeCommitted: { [preferredClipsDirectory, legacyClipsDirectory] sourceId, _ in
                        SpeakerClipLibrary.deleteClips(
                            for: sourceId,
                            preferredClipsDirectory: preferredClipsDirectory,
                            legacyClipsDirectory: legacyClipsDirectory
                        )
                    }
                )
            )
            if !outcome.succeeded {
                AppLogger.speakers.error(
                    "Manual speaker merge failed",
                    [
                        "sourceId": sourceId.uuidString,
                        "targetId": targetId.uuidString,
                    ])
            }
            didMerge = outcome.succeeded
        } catch {
            Self.reportMutationFailure(error, engine: "speakers", profileId: sourceId)
        }
        return finishMerge(
            targetId: targetId,
            copiedWavSHA256: transfer.copiedWavSHA256,
            didMerge: didMerge
        )
    }

    private func transferClipOnMerge(from sourceId: UUID, to targetId: UUID) -> SpeakerClipMergeTransfer {
        let transfer = SpeakerClipLibrary.transferOnMerge(
            from: sourceId,
            to: targetId,
            preferredClipsDirectory: preferredClipsDirectory,
            legacyClipsDirectory: legacyClipsDirectory
        )
        if !transfer.succeeded {
            AppLogger.speakers.error(
                "Speaker merge left the source in place after a failed clip copy",
                [
                    "sourceId": sourceId.uuidString,
                    "targetId": targetId.uuidString,
                ]
            )
        }
        return transfer
    }

    /// When the people merge fails after a copy, drop the kept person's
    /// inherited clip only if it still is that exact copy.
    private func finishMerge(
        targetId: UUID,
        copiedWavSHA256: String?,
        didMerge: Bool
    ) -> Bool {
        if !didMerge, let copiedWavSHA256 {
            SpeakerClipLibrary.rollbackCopiedClip(
                for: targetId,
                copiedWavSHA256: copiedWavSHA256,
                preferredClipsDirectory: preferredClipsDirectory
            )
        }
        return didMerge
    }

    /// Surfaces a `SpeakerIdentityMutationService.MutationError` beyond the local log —
    /// specifically `.transcriptRestoreFailed`, where the DB and a saved transcript may now
    /// permanently disagree and a caller that only checked `outcome.succeeded` would never
    /// see it (this path throws instead of returning a plain `Outcome`). Privacy-safe:
    /// only a profile id (opaque UUID, not a name) and a file count go out, never a path or
    /// display name.
    nonisolated private static func reportMutationFailure(
        _ error: Error,
        engine: String,
        profileId: UUID
    ) {
        AppLogger.speakers.error(
            "Manual speaker identity mutation failed",
            [
                "profileId": profileId.uuidString,
                "error": error.localizedDescription,
            ])
        guard case SpeakerIdentityMutationService.MutationError.transcriptRestoreFailed(let fileCount) = error else {
            return
        }
        DispatchQueue.main.async {
            EventReporter.shared.capture(
                level: .error,
                engine: engine,
                event: "speaker_identity_transcript_restore_failed",
                message: "Speaker identity rollback could not restore one or more transcripts",
                context: [
                    "profileId": profileId.uuidString,
                    "fileCount": "\(fileCount)",
                ]
            )
        }
    }
}
