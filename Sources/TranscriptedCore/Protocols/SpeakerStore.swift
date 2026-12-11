import Foundation

// MARK: - Speaker Database Protocol
// Conformer: SpeakerDatabase

public protocol SpeakerStore: Sendable {
    /// Add a new speaker or update an existing profile with a new embedding
    func addOrUpdateSpeaker(embedding: [Float], existingId: UUID?) -> SpeakerProfile

    /// Add a new speaker or update an existing matched profile with an explicit EMA blend weight.
    ///
    /// `blendAlpha == 0` records the appearance (call-count / last-seen) **without** altering the
    /// stored voiceprint — used by the write-time contamination gate when a match is too marginal
    /// or ambiguous to safely adapt the fingerprint. Higher alpha blends as normal. See
    /// `SpeakerWritePathPolicy.voiceprintBlendAlpha`.
    func addOrUpdateSpeaker(embedding: [Float], existingId: UUID?, blendAlpha: Float) -> SpeakerProfile

    /// Get a specific speaker profile by ID
    func getSpeaker(id: UUID) -> SpeakerProfile?

    /// Get all speaker profiles
    func allSpeakers() -> [SpeakerProfile]

    /// Set the display name for a speaker
    func setDisplayName(id: UUID, name: String, source: String)

    /// Set the display name, throwing when the profile row is gone
    func requireDisplayNameUpdate(id: UUID, name: String, source: String) throws

    /// Restore a profile to a previously snapshotted state.
    func restoreProfile(_ profile: SpeakerProfile)

    /// Take one meeting's match back from a profile (a review row corrected or discarded)
    /// without overwriting its name or any match that landed after the snapshot.
    func revertMatchContribution(snapshot: SpeakerProfile)

    /// Take one meeting's match back from a profile, identifying the rejected session's
    /// embedding when available so its provenance row can be removed precisely even if
    /// another meeting landed before review finished.
    func revertMatchContribution(snapshot: SpeakerProfile, rejectedEmbedding: [Float]?)

    /// Delete a speaker profile
    func deleteSpeaker(id: UUID)

    /// Merge two speaker profiles (source absorbed into target)
    func mergeProfiles(sourceId: UUID, into targetId: UUID) throws

    /// Apply an ordered naming mutation batch under one persistence boundary.
    func performMutationBatch(_ mutations: () throws -> Void) throws

    /// Record distinct meetings where the user explicitly confirmed an identity.
    /// These rows—not passive appearances—control silent auto-recognition maturity.
    func recordUserConfirmations(_ confirmations: [SpeakerUserConfirmation]) throws

    /// Make every later confirmation for `transcriptId` count toward `meetingId`
    /// instead (an imported file's content-based meeting id), whichever path records
    /// it: the review, a re-transcription, Settings, or a merge.
    func recordConfirmationMeetingAlias(transcriptId: UUID, meetingId: UUID) throws

    /// Merge obvious duplicates while preserving profiles that are still tied to pending review rows
    func mergeDuplicates(protecting protectedIds: Set<UUID>)

    /// Remove weak/unnamed profiles while keeping ones an open speaker review still references
    func pruneWeakProfiles(protecting protectedIds: Set<UUID>)

    /// The profile that now holds `profileId` after merges that were not undone, if any.
    func mergeSurvivorId(of profileId: UUID) -> UUID?

    /// Every id merged into `profileId` (directly or through a chain) by merges not undone.
    func mergedAliasIds(of profileId: UUID) -> Set<UUID>

    /// Record that a match suggestion was rejected by the user.
    func incrementDisputeCount(id: UUID)

    /// Reset dispute count for a confirmed speaker
    func resetDisputeCount(id: UUID)

    /// Record a batch of lifeline outcomes (one review submit / one saved meeting)
    func recordMatchOutcomes(_ outcomes: [SpeakerMatchOutcome])

    /// Most-recent-first lifeline outcomes for a profile, for health/demotion decisions
    func recentMatchOutcomes(profileId: UUID, limit: Int) -> [SpeakerMatchOutcome]

    /// Record a rejected embedding as a negative exemplar ("explicitly not this person") against the
    /// profile it was wrongly matched to. Written when a user corrects a mis-identified speaker.
    func recordNegativeExemplar(profileId: UUID, embedding: [Float])

    /// All negative exemplars grouped by profile id, fetched once per recording so the matcher can
    /// veto profiles whose rejected samples a candidate embedding too closely resembles.
    func negativeExemplarsByProfile() -> [UUID: [[Float]]]
}
