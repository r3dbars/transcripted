import Foundation
import Combine

/// Manages the queue of failed transcriptions with persistent storage
@MainActor
public class FailedTranscriptionManager: ObservableObject {
    public enum AudioReferenceHealingError: Error {
        case audioRootUnavailable
        case deletionPending
        case persistenceFailed
    }

    @Published public var failedTranscriptions: [FailedTranscription] = []

    static let pendingDeletionFilename = "pending_failed_transcription_deletions.json"

    private struct PendingDeletion: Codable, Equatable {
        let id: UUID
    }

    private let storageURL: URL
    private let pendingDeletionURL: URL
    /// Scratch plus every archive root seen this session. Roots are only
    /// added, never dropped, so a row from an earlier library stays safe to
    /// retry or delete after a switch.
    private(set) var allowedAudioRoots: [URL]
    /// `<meetings>/audio` of the current library; see `refreshAudioArchiveRoot()`.
    private(set) var audioArchiveRoot: URL
    private let transcriptsProvider: (@Sendable () -> URL)?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var pendingDeletions: [PendingDeletion] = []
    /// Queue rows that still belong to a previously selected capture library.
    /// Keep them durable but out of the active UI until that library is selected
    /// again. This prevents both destructive rewrites and unsafe retries against
    /// paths outside the currently approved audio roots.
    private var unavailableRelocatedEntries: [FailedTranscription] = []
    private let relocatedAudioFileSystem: RelocatedCaptureAudioPolicy.FileSystem

    public convenience init(paths: CoreStoragePaths = .default) {
        self.init(paths: paths, relocatedAudioFileSystem: .live)
    }

    init(paths: CoreStoragePaths, relocatedAudioFileSystem: RelocatedCaptureAudioPolicy.FileSystem) {
        self.relocatedAudioFileSystem = relocatedAudioFileSystem.withFreshReachability()
        // Ensure the parent folder exists before first save; the load pass tolerates a missing file.
        do {
            try FileManager.default.createDirectory(
                at: paths.failedQueue.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } catch {
            AppLogger.pipeline.error("Failed to create failed transcription directory", [
                "path": paths.failedQueue.deletingLastPathComponent().path,
                "error": error.localizedDescription
            ])
        }
        self.storageURL = paths.failedQueue
        self.transcriptsProvider = paths.transcriptsProvider
        self.pendingDeletionURL = paths.failedQueue.deletingLastPathComponent()
            .appendingPathComponent(Self.pendingDeletionFilename)
        self.audioArchiveRoot = Self.canonicalDirectoryURL(
            paths.transcripts.appendingPathComponent("audio", isDirectory: true)
        )
        self.allowedAudioRoots = [
            paths.audioCaptures,
            paths.transcripts
                .appendingPathComponent("audio", isDirectory: true),
        ].map(Self.canonicalDirectoryURL)

        // Configure date encoding/decoding
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601

        // Load existing failed transcriptions. User-visible failed meetings stay
        // queued until the user retries, deletes, or the age-based cleanup runs.
        let failedQueueDidDecode = loadFailedTranscriptions()
        loadPendingDeletions()
        resumePendingDeletions(failedQueueDidDecode: failedQueueDidDecode)
    }

    /// Re-resolves the archive root through the host's live meetings folder,
    /// so a library switched this session is where retry looks for moved
    /// audio. Earlier roots stay allowed.
    func refreshAudioArchiveRoot() {
        guard let transcriptsProvider else { return }
        let current = Self.canonicalDirectoryURL(
            transcriptsProvider().appendingPathComponent("audio", isDirectory: true)
        )
        audioArchiveRoot = current
        if !allowedAudioRoots.contains(current) {
            allowedAudioRoots.append(current)
        }
    }

    /// Loads failed transcriptions from disk
    private func loadFailedTranscriptions() -> Bool {
        guard FileManager.default.fileExists(atPath: storageURL.path) else {
            AppLogger.pipeline.debug("No existing failed transcriptions file")
            return false
        }

        do {
            let data = try Data(contentsOf: storageURL)
            let loaded = try decoder.decode([FailedTranscription].self, from: data)

            var healedCount = 0
            var removedCount = 0
            var unavailableCount = 0
            var reconciledEntries: [FailedTranscription] = []
            unavailableRelocatedEntries = []

            for loadedEntry in loaded {
                let relocation = healRelocatedAudioReferences(of: loadedEntry)
                if relocation.didHeal {
                    healedCount += 1
                }
                let relocatedEntry = relocation.entry

                // Security: audio file paths are deserialized from a JSON file that the user could
                // tamper with. Canonicalize first, then only accept files under Transcripted-owned
                // scratch/archive audio roots so cleanup cannot be redirected to arbitrary files.
                let micSafe = isSafeAudioURL(relocatedEntry.micAudioURL)
                let systemSafe = relocatedEntry.systemAudioURL.map(isSafeAudioURL) ?? true
                guard micSafe && systemSafe else {
                    // A path outside the current roots is usually tampering —
                    // but it is also exactly what "switch capture library
                    // without copying" leaves behind. `healRelocatedAudioReferences`
                    // above only heals when the file already exists under the
                    // NEW root, i.e. only on the copy path. Dropping the entry
                    // here counts it as `removedCount` while `unavailableCount`
                    // stays 0, so the queue file is rewritten without it and
                    // the row (title, error, retry count, one-click retry) is
                    // gone for good — switching the library back does not
                    // restore it. Keep entries whose archived audio is still on
                    // disk or can't be checked right now (see the policy).
                    // `saveFailedTranscriptions` persists them, so they don't
                    // block saving other rows' reconciliation.
                    if RelocatedCaptureAudioPolicy.shouldKeep(
                        micAudioURL: Self.canonicalFileURL(relocatedEntry.micAudioURL),
                        systemAudioURL: relocatedEntry.systemAudioURL.map(Self.canonicalFileURL),
                        fileSystem: relocatedAudioFileSystem
                    ) {
                        AppLogger.pipeline.warning("Kept failed transcription whose audio is outside the current capture library", [
                            "id": relocatedEntry.id.uuidString,
                            "micURL": relocatedEntry.micAudioURL.lastPathComponent
                        ])
                        unavailableRelocatedEntries.append(relocatedEntry)
                        continue
                    }
                    AppLogger.pipeline.error("Rejected failed transcription entry with out-of-sandbox audio path", [
                        "micURL": relocatedEntry.micAudioURL.path,
                        "systemURL": relocatedEntry.systemAudioURL?.path ?? "none"
                    ])
                    removedCount += 1
                    continue
                }

                // Heal stale audio references before the existence filter. A crash
                // between the merger's segment cleanup and the queue repoint leaves
                // an entry pointing at a deleted pre-merge WAV while
                // `<stem>_merged.wav` sits on disk — dropping that entry here would
                // make the meeting disappear permanently.
                let reconciliation = reconcileAudioReferences(of: relocatedEntry)
                if reconciliation.didHeal {
                    healedCount += 1
                }
                if reconciliation.hasUnavailableAudio {
                    unavailableCount += 1
                }
                guard let entry = reconciliation.entry else {
                    removedCount += 1
                    continue
                }
                reconciledEntries.append(entry)
            }
            failedTranscriptions = reconciledEntries

            // Save back if we filtered or healed any, unless a missing file may
            // be caused by an unavailable library/volume. In that case, keep the
            // in-memory queue visible and avoid making any destructive rewrite.
            if removedCount > 0 || healedCount > 0 {
                AppLogger.pipeline.info("Reconciled failed transcription entries on load", [
                    "removed": "\(removedCount)",
                    "healed": "\(healedCount)",
                    "unavailable": "\(unavailableCount)"
                ])
                if unavailableCount == 0 {
                    saveFailedTranscriptions()
                } else {
                    AppLogger.pipeline.warning("Skipped saving failed transcription reconciliation because audio root is unavailable", [
                        "unavailable": "\(unavailableCount)"
                    ])
                }
            }

            AppLogger.pipeline.info("Loaded failed transcriptions", ["count": "\(failedTranscriptions.count)"])
            return true
        } catch {
            // Backup corrupt file before it gets overwritten on next save; a unique name so an older backup can't block it
            let backupURL = storageURL.deletingLastPathComponent().appendingPathComponent("failed_transcriptions_backup_\(DateFormattingHelper.formatFilenamePrecise(Date())).json")
            do {
                try FileManager.default.copyItem(at: storageURL, to: backupURL)
            } catch {
                AppLogger.pipeline.error("Failed to back up corrupt failed transcriptions file", [
                    "source": storageURL.path,
                    "backup": backupURL.path,
                    "error": error.localizedDescription
                ])
            }
            AppLogger.pipeline.error("Corrupt failed transcriptions file, backed up", ["error": "\(error)"])
            return false
        }
    }

    /// Saves failed transcriptions to disk
    @discardableResult
    func saveFailedTranscriptions(_ entries: [FailedTranscription]? = nil) -> Bool {
        let activeEntries = entries ?? failedTranscriptions
        let activeIDs = Set(activeEntries.map(\.id))
        let entriesToPersist = activeEntries + unavailableRelocatedEntries.filter {
            !activeIDs.contains($0.id)
        }
        do {
            let data = try encoder.encode(entriesToPersist)
            try data.write(to: storageURL, options: .atomic)
            FileManager.default.restrictToOwnerOnly(atPath: storageURL.path)
            AppLogger.pipeline.info("Saved failed transcriptions", ["count": "\(entriesToPersist.count)"])
            return true
        } catch {
            AppLogger.pipeline.error("Error saving failed transcriptions", ["error": "\(error)"])
            return false
        }
    }

    private func loadPendingDeletions() {
        guard FileManager.default.fileExists(atPath: pendingDeletionURL.path) else { return }
        do {
            let data = try Data(contentsOf: pendingDeletionURL)
            pendingDeletions = try decoder.decode([PendingDeletion].self, from: data)
        } catch {
            AppLogger.pipeline.error("Could not load pending failed transcription deletions", [
                "errorType": "\(type(of: error))"
            ])
        }
    }

    private func savePendingDeletions() -> Bool {
        do {
            if pendingDeletions.isEmpty {
                if FileManager.default.fileExists(atPath: pendingDeletionURL.path) {
                    try MeetingRecordingJournalStore.unlinkFileOnly(at: pendingDeletionURL)
                }
            } else {
                let data = try encoder.encode(pendingDeletions)
                try data.write(to: pendingDeletionURL, options: .atomic)
                FileManager.default.restrictToOwnerOnly(atPath: pendingDeletionURL.path)
            }
            return true
        } catch {
            AppLogger.pipeline.error("Could not persist pending failed transcription deletions", [
                "errorType": "\(type(of: error))"
            ])
            return false
        }
    }

    private func registerPendingDeletion(for failed: FailedTranscription) -> Bool {
        guard !pendingDeletions.contains(where: { $0.id == failed.id }) else { return true }
        let pending = PendingDeletion(id: failed.id)
        pendingDeletions.append(pending)
        guard savePendingDeletions() else {
            pendingDeletions.removeAll { $0.id == failed.id }
            return false
        }
        return true
    }

    func hasPendingDeletion(id: UUID) -> Bool {
        pendingDeletions.contains(where: { $0.id == id })
    }

    private func completePendingDeletion(id: UUID) {
        let previous = pendingDeletions
        pendingDeletions.removeAll { $0.id == id }
        if !savePendingDeletions() {
            pendingDeletions = previous
        }
    }

    private func resumePendingDeletions(failedQueueDidDecode: Bool) {
        for pending in pendingDeletions {
            // The sidecar is durable intent, not an authority for paths. Resolve
            // the already validated queue row by ID so a modified marker cannot
            // redirect deletion elsewhere inside the broad managed audio roots.
            guard let failed = failedTranscriptions.first(where: { $0.id == pending.id }) else {
                // A capture-library switch deliberately keeps validated rows
                // durable but out of the active queue. Keep the user's deletion
                // intent beside that row until its library is active again and
                // the paths are inside the approved cleanup roots.
                if unavailableRelocatedEntries.contains(where: { $0.id == pending.id }) {
                    continue
                }
                // Absence is terminal only when the canonical queue decoded.
                // A missing/corrupt queue may be recoverable from its backup;
                // retain deletion intent rather than orphaning its audio.
                if failedQueueDidDecode {
                    completePendingDeletion(id: pending.id)
                }
                continue
            }
            let referencedAudioURLs = [failed.micAudioURL, failed.systemAudioURL].compactMap { $0 }
            guard referencedAudioURLs.allSatisfy(isSafeAudioURL),
                  areReferencedManagedAudioRootsReachable(for: failed) else {
                // A missing path under an offline capture/archive root is not a
                // completed deletion. Keep the row and marker until the volume
                // returns, then retry from the canonical row.
                continue
            }
            let didDiscard = MeetingRecordingJournalStore.discardRecordingArtifacts(
                micAudioURL: failed.micAudioURL,
                systemAudioURL: failed.systemAudioURL,
                allowedRoots: allowedAudioRoots
            )
            guard didDiscard else { continue }

            let retainedEntries = failedTranscriptions.filter { $0.id != pending.id }
            guard saveFailedTranscriptions(retainedEntries) else { continue }
            failedTranscriptions = retainedEntries
            completePendingDeletion(id: pending.id)
        }
    }

    /// Adds a new failed transcription to the queue
    @discardableResult
    public func addFailedTranscription(
        id: UUID = UUID(),
        micAudioURL: URL,
        systemAudioURL: URL?,
        errorMessage: String,
        meetingTitle: String? = nil,
        sourceApp: String? = nil,
        recordingDate: Date? = nil,
        errorKind: PipelineErrorKind? = nil,
        splitLocalSpeakers: Bool = false,
        languageSelection: TranscriptionLanguageSelection = .automatic,
        micOnlyByChoice: Bool = false,
        confirmationMeetingId: UUID? = nil
    ) -> Bool {
        // Security: validate incoming audio URLs before they ever reach the queue.
        // The on-disk load path already re-checks sandboxing, but without this guard an
        // in-memory caller could enqueue an arbitrary file path and trigger deletion before
        // the next reload.
        guard areSafeAudioURLsAfterRootRefresh(micAudioURL, systemAudioURL) else {
            AppLogger.pipeline.error("Rejected failed transcription with out-of-sandbox audio path", [
                "micURL": micAudioURL.path,
                "systemURL": systemAudioURL?.path ?? "none"
            ])
            return false
        }

        let failed = FailedTranscription(
            id: id,
            recordingDate: recordingDate,
            micAudioURL: micAudioURL,
            systemAudioURL: systemAudioURL,
            errorMessage: errorMessage,
            meetingTitle: meetingTitle,
            sourceApp: sourceApp,
            errorKind: errorKind,
            splitLocalSpeakers: splitLocalSpeakers,
            languageSelection: languageSelection,
            micOnlyByChoice: micOnlyByChoice,
            confirmationMeetingId: confirmationMeetingId
        )

        failedTranscriptions.append(failed)
        let didPersist = saveFailedTranscriptions()
        if !didPersist {
            failedTranscriptions.removeAll { $0.id == failed.id }
        }

        AppLogger.pipeline.info("Added failed transcription", [
            "id": "\(failed.id)",
            "persisted": "\(didPersist)"
        ])
        return didPersist
    }

    @discardableResult
    public func updateFailedTranscriptionAudio(
        id: UUID,
        micAudioURL: URL,
        systemAudioURL: URL?
    ) -> Bool {
        // Once durable deletion intent exists, keep the canonical row stable.
        // Late stop finalization remains owned by its journal (which includes
        // merged segments), while archive/compression callers roll back their
        // newly created output when this update returns false.
        guard !pendingDeletions.contains(where: { $0.id == id }) else {
            AppLogger.pipeline.warning("Rejected failed transcription audio update while deletion is pending", [
                "id": id.uuidString
            ])
            return false
        }
        guard areSafeAudioURLsAfterRootRefresh(micAudioURL, systemAudioURL) else {
            AppLogger.pipeline.error("Rejected failed transcription audio update with out-of-sandbox path", [
                "id": id.uuidString,
                "micURL": micAudioURL.path,
                "systemURL": systemAudioURL?.path ?? "none"
            ])
            return false
        }
        guard let index = failedTranscriptions.firstIndex(where: { $0.id == id }) else {
            return false
        }

        let existing = failedTranscriptions[index]
        var updated = existing
        updated.micAudioURL = micAudioURL
        updated.systemAudioURL = systemAudioURL
        failedTranscriptions[index] = updated

        let didPersist = saveFailedTranscriptions()
        if !didPersist {
            failedTranscriptions[index] = existing
        }
        AppLogger.pipeline.info("Updated failed transcription audio", [
            "id": "\(id)",
            "persisted": "\(didPersist)"
        ])
        return didPersist
    }

    /// Reuses the same safe merged-sibling reconciliation as launch recovery
    /// before Retry treats a missing provisional segment as permanent loss.
    /// This closes the short window after a full-fidelity merge deletes its
    /// source segments but before the app-level late-completion handoff updates
    /// the failed row.
    public func healMissingAudioReferencesForRetry(id: UUID) throws -> FailedTranscription? {
        guard let index = failedTranscriptions.firstIndex(where: { $0.id == id }) else {
            return nil
        }
        guard !pendingDeletions.contains(where: { $0.id == id }) else {
            throw AudioReferenceHealingError.deletionPending
        }

        let existing = failedTranscriptions[index]
        // A library Move copies `<stem>_audio` folders into the new library
        // and trashes the originals, so look there before treating the audio
        // as lost.
        refreshAudioArchiveRoot()
        let relocated = healRelocatedAudioReferences(of: existing)
        let moved = healMovedAudioReferences(of: relocated.entry)
        let reconciliation = reconcileAudioReferences(of: moved.entry)
        if reconciliation.hasUnavailableAudio {
            throw AudioReferenceHealingError.audioRootUnavailable
        }
        guard relocated.didHeal || moved.didHeal || reconciliation.didHeal,
              let healed = reconciliation.entry else {
            return existing
        }

        failedTranscriptions[index] = healed
        let didPersist = saveFailedTranscriptions()
        if !didPersist {
            failedTranscriptions[index] = existing
            throw AudioReferenceHealingError.persistenceFailed
        }
        AppLogger.pipeline.info("Reconciled failed transcription audio before retry", [
            "id": id.uuidString,
            "persisted": "\(didPersist)"
        ])
        return healed
    }

    /// Removes a failed transcription from the queue.
    @discardableResult
    public func removeFailedTranscription(id: UUID) -> Bool {
        // A durable delete owns the terminal transition. An alternate metadata
        // completion must not erase the canonical row before pending cleanup
        // resolves its journal/audio inventory on a later launch.
        guard !pendingDeletions.contains(where: { $0.id == id }) else {
            return false
        }
        guard let index = failedTranscriptions.firstIndex(where: { $0.id == id }) else {
            return false
        }

        var updatedEntries = failedTranscriptions
        updatedEntries.remove(at: index)
        let didPersist = saveFailedTranscriptions(updatedEntries)
        if didPersist {
            // Publish absence only after the candidate queue is durable. A
            // transient remove/rollback would otherwise look terminal to the
            // meeting finalization owner and could discard late audio.
            failedTranscriptions = updatedEntries
        }

        AppLogger.pipeline.info("Removed failed transcription", [
            "id": "\(id)",
            "persisted": "\(didPersist)"
        ])
        return didPersist
    }

    @discardableResult
    public func updateFailedTranscriptionError(
        id: UUID,
        errorMessage: String,
        errorKind: PipelineErrorKind? = nil
    ) -> Bool {
        guard let index = failedTranscriptions.firstIndex(where: { $0.id == id }) else {
            return false
        }

        let existing = failedTranscriptions[index]
        var updated = existing
        updated.errorMessage = errorMessage
        updated.errorKind = errorKind
        failedTranscriptions[index] = updated

        let didPersist = saveFailedTranscriptions()
        if !didPersist {
            failedTranscriptions[index] = existing
        }
        AppLogger.pipeline.info("Updated failed transcription error", [
            "id": "\(id)",
            "persisted": "\(didPersist)"
        ])
        return didPersist
    }

    /// Removes a failed transcription and deletes its audio files.
    @discardableResult
    public func deleteFailedTranscription(id: UUID) -> Bool {
        guard let index = failedTranscriptions.firstIndex(where: { $0.id == id }) else {
            return false
        }
        let failed = failedTranscriptions[index]
        var retainedEntries = failedTranscriptions
        retainedEntries.remove(at: index)

        // Persist deletion intent before touching audio. If cleanup is denied,
        // the visible row stays put; if queue persistence later fails after
        // cleanup, the marker finishes metadata removal on the next launch.
        guard registerPendingDeletion(for: failed) else { return false }
        guard areReferencedManagedAudioRootsReachable(for: failed) else { return false }

        let didDiscard = MeetingRecordingJournalStore.discardRecordingArtifacts(
            micAudioURL: failed.micAudioURL,
            systemAudioURL: failed.systemAudioURL,
            allowedRoots: allowedAudioRoots
        )
        guard didDiscard else { return false }

        let didPersistRemoval = saveFailedTranscriptions(retainedEntries)
        failedTranscriptions = retainedEntries
        if didPersistRemoval {
            completePendingDeletion(id: id)
        } else {
            AppLogger.pipeline.warning("Deferred failed transcription metadata removal to pending deletion recovery", [
                "id": id.uuidString
            ])
        }
        removeEmptyAudioArchiveDirectoryIfNeeded(containing: failed.micAudioURL)
        if let systemURL = failed.systemAudioURL {
            removeEmptyAudioArchiveDirectoryIfNeeded(containing: systemURL)
        }

        return true
    }

    /// Increments retry count for a failed transcription
    public func incrementRetryCount(id: UUID) {
        guard let index = failedTranscriptions.firstIndex(where: { $0.id == id }) else {
            return
        }

        failedTranscriptions[index].retryCount += 1
        failedTranscriptions[index].lastRetryDate = Date()
        saveFailedTranscriptions()

        AppLogger.pipeline.info("Incremented retry count", ["id": "\(id)", "retryCount": "\(failedTranscriptions[index].retryCount)"])
    }

    /// Gets the total number of failed transcriptions
    public var count: Int {
        return failedTranscriptions.count
    }

    /// Cleans up failed transcriptions older than the specified number of days
    public func cleanupOldFailedTranscriptions(olderThanDays days: Int) {
        // Nil-coalesce: date arithmetic rarely returns nil, but force unwrap would crash on edge cases
        let cutoffDate = Calendar.current.date(byAdding: .day, value: -days, to: Date()) ?? Date()

        // Offline-library rows age out too, except those still pending deletion.
        let previousRelocated = unavailableRelocatedEntries
        unavailableRelocatedEntries.removeAll { entry in entry.timestamp < cutoffDate && !pendingDeletions.contains { $0.id == entry.id } }
        if unavailableRelocatedEntries.count != previousRelocated.count, !saveFailedTranscriptions() {
            unavailableRelocatedEntries = previousRelocated
        }

        let oldFailureIDs = failedTranscriptions
            .filter { $0.timestamp < cutoffDate }
            .map(\.id)
        guard !oldFailureIDs.isEmpty else {
            AppLogger.pipeline.info("Cleaned up old failed transcriptions", ["count": "0", "olderThanDays": "\(days)"])
            return
        }

        let removedCount = oldFailureIDs.reduce(into: 0) { count, id in
            if deleteFailedTranscription(id: id) {
                count += 1
            }
        }

        AppLogger.pipeline.info("Cleaned up old failed transcriptions", ["count": "\(removedCount)", "olderThanDays": "\(days)"])
    }

    private func removeEmptyAudioArchiveDirectoryIfNeeded(containing url: URL) {
        let directory = url.deletingLastPathComponent()
        guard directory.lastPathComponent.hasSuffix("_audio"),
              isSafeAudioURL(directory),
              let remaining = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
              ),
              remaining.isEmpty else {
            return
        }

        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            AppLogger.pipeline.warning("Failed to remove empty failed-audio directory", [
                "errorType": "\(type(of: error))"
            ])
        }
    }
}
