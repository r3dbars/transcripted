import SwiftUI
import AppKit
import Combine
import TranscriptedCore

/// Builds the page's snapshot off the main actor: sorted people, duplicate
/// pairs and merge targets, clip files and quotes, and the review queue.
/// `refresh()` and every background edit publish one through `applySnapshot`.
extension SpeakerPeopleSettingsViewModel {
    struct Snapshot {
        let profiles: [SpeakerProfile]
        let duplicateCandidates: [SpeakerDuplicateCandidate]
        let duplicateProfileIDs: Set<UUID>
        let duplicateCountsByProfileID: [UUID: Int]
        let mergeTargetIndex: SpeakerMergeTargetIndex
        let clipURLsByProfileID: [UUID: URL]
        let clipQuotesByProfileID: [UUID: String]
        let reviewQueueItems: [SpeakerPendingReviewItem]
        let undoableMergesByTargetID: [UUID: SpeakerSettingsStore.MergeRecord]
        let namingStandingsByProfileID: [UUID: SpeakerNamingStanding]
        var profileSurvivors: [UUID: UUID] = [:]
    }

    /// The store pointed at the meetings folder this snapshot or edit reads.
    /// With no folder it is the store as given: only people-database reads and
    /// edits that rewrite no transcript may use it.
    nonisolated static func store(
        _ speakerDatabase: SpeakerSettingsStore,
        transcriptDirectory: URL?,
        preferredClipsDirectory: URL,
        legacyClipsDirectory: URL
    ) -> SpeakerSettingsStore {
        guard let transcriptDirectory else { return speakerDatabase }
        return speakerDatabase.configured(
            transcriptDirectory: transcriptDirectory, preferredClipsDirectory: preferredClipsDirectory,
            legacyClipsDirectory: legacyClipsDirectory
        )
    }

    nonisolated static func snapshot(
        from speakerDatabase: SpeakerSettingsStore,
        transcriptDirectory: URL?,
        preferredClipsDirectory: URL,
        legacyClipsDirectory: URL,
        duplicateCache: SpeakerDuplicateSnapshotCache
    ) -> Snapshot {
        let profiles = sortedProfiles(from: speakerDatabase)
        // Look up each visible speaker's newest still-undoable merge directly (indexed
        // per-target query) so undo never disappears once merge history grows past a cap.
        var undoableMergesByTargetID: [UUID: SpeakerSettingsStore.MergeRecord] = [:]
        for profile in profiles {
            if let record = speakerDatabase.undoableMerge(forTargetId: profile.id) {
                undoableMergesByTargetID[profile.id] = record
            }
        }
        var result = snapshot(
            from: profiles,
            transcriptDirectory: transcriptDirectory,
            preferredClipsDirectory: preferredClipsDirectory,
            legacyClipsDirectory: legacyClipsDirectory,
            undoableMergesByTargetID: undoableMergesByTargetID,
            namingStandingsByProfileID: speakerDatabase.namingStandings(for: profiles),
            duplicateCache: duplicateCache
        )
        let current = Set(profiles.map(\.id))
        let missing = Set(result.reviewQueueItems.flatMap { $0.meetingSpeakers.compactMap(\.profileID) }).subtracting(current)
        result.profileSurvivors = speakerDatabase.mergeSurvivors(of: missing)
        return result
    }

    nonisolated static func snapshot(
        from profiles: [SpeakerProfile],
        transcriptDirectory: URL?,
        preferredClipsDirectory: URL,
        legacyClipsDirectory: URL,
        undoableMergesByTargetID: [UUID: SpeakerSettingsStore.MergeRecord],
        namingStandingsByProfileID: [UUID: SpeakerNamingStanding],
        duplicateCache: SpeakerDuplicateSnapshotCache
    ) -> Snapshot {
        let duplicateCandidates = duplicateCache.candidates(from: profiles, build: duplicateCandidates)
        var duplicateCountsByProfileID: [UUID: Int] = [:]
        var duplicatePeerIDsByProfileID: [UUID: Set<UUID>] = [:]

        for candidate in duplicateCandidates {
            let sourceID = candidate.source.id
            let targetID = candidate.target.id
            duplicateCountsByProfileID[sourceID, default: 0] += 1
            duplicateCountsByProfileID[targetID, default: 0] += 1
            duplicatePeerIDsByProfileID[sourceID, default: []].insert(targetID)
            duplicatePeerIDsByProfileID[targetID, default: []].insert(sourceID)
        }

        let duplicateProfileIDs = Set(duplicateCountsByProfileID.keys)
        let mergeTargetIndex = SpeakerMergeTargetIndex(
            profiles: profiles,
            duplicatePeerIDsByProfileID: duplicatePeerIDsByProfileID
        )

        var clipURLsByProfileID: [UUID: URL] = [:]
        var clipQuotesByProfileID: [UUID: String] = [:]
        for profile in profiles {
            if let url = SpeakerClipLibrary.clipURL(
                for: profile.id,
                preferredClipsDirectory: preferredClipsDirectory,
                legacyClipsDirectory: legacyClipsDirectory
            ) {
                clipURLsByProfileID[profile.id] = url
                if let quote = SpeakerClipLibrary.sampleText(nextTo: url) {
                    clipQuotesByProfileID[profile.id] = quote
                }
            }
        }

        // An unavailable library has no meetings to review; never scan a
        // stand-in folder for them.
        let reviewQueueItems = transcriptDirectory.map {
            SpeakerReviewQueueScanner.loadPendingItems(
                transcriptsDirectory: $0,
                profiles: profiles,
                clipURLsByProfileID: clipURLsByProfileID,
                clipQuotesByProfileID: clipQuotesByProfileID
            )
        } ?? []

        return Snapshot(
            profiles: profiles,
            duplicateCandidates: duplicateCandidates,
            duplicateProfileIDs: duplicateProfileIDs,
            duplicateCountsByProfileID: duplicateCountsByProfileID,
            mergeTargetIndex: mergeTargetIndex,
            clipURLsByProfileID: clipURLsByProfileID,
            clipQuotesByProfileID: clipQuotesByProfileID,
            reviewQueueItems: reviewQueueItems,
            undoableMergesByTargetID: undoableMergesByTargetID,
            namingStandingsByProfileID: namingStandingsByProfileID
        )
    }

    nonisolated static func sortedProfiles(from speakerDatabase: SpeakerSettingsStore) -> [SpeakerProfile] {
        speakerDatabase.allSpeakers().sorted { lhs, rhs in
            let lhsNamed = (lhs.displayName?.isEmpty == false)
            let rhsNamed = (rhs.displayName?.isEmpty == false)
            if lhsNamed != rhsNamed { return lhsNamed && !rhsNamed }
            if lhs.callCount != rhs.callCount { return lhs.callCount > rhs.callCount }
            return lhs.lastSeen > rhs.lastSeen
        }
    }
}
