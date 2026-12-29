import AVFoundation
import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

enum MeetingAudioStorageManager {
    private static let staleTemporaryAudioAge: TimeInterval = 6 * 60 * 60
    private static let managedAudioStems = ["microphone", "microphone_placeholder", "system_audio", "recording", "playback"]
    /// Where the uncompressed playback mix is built. An hour of stereo WAV is
    /// over a gigabyte, and the capture library may sit in a folder that syncs
    /// (Obsidian, iCloud Drive, a NAS), so only the finished M4A goes there.
    static var defaultPlaybackMixStagingDirectory: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("TranscriptedPlaybackMix", isDirectory: true)
    }
    // The migration snapshots whole audio directories. Invalidate in-flight
    // exports before that snapshot, so only a fresh pass retires private WAVs.
    // All access is under the transcript serializer, off the main actor.
    nonisolated(unsafe) private static var migrationGeneration = 0
    nonisolated(unsafe) private(set) static var migrations = 0

    /// Libraries whose captures were copied elsewhere since launch. A pass
    /// that started there must not publish into it or delete private audio
    /// that now belongs to the new library.
    nonisolated(unsafe) private static var retiredLibraries: Set<String> = []

    /// Failed meetings being moved into the library right now, and library
    /// copies waiting for them. Same serializer as the counters above.
    nonisolated(unsafe) private static var failedPromotions = 0
    nonisolated(unsafe) private static var migrationsWaiting: [CheckedContinuation<Void, Never>] = []

    /// Call before planning a library copy. Returns once no failed meeting is
    /// half published, so the copy takes both of its tracks or neither.
    static func beginLibraryMigration() async {
        setLibraryMigrationActive(true)
        await withCheckedContinuation { continuation in
            MeetingTranscriptFileUpdateSerializer.sync {
                if failedPromotions == 0 { continuation.resume() } else { migrationsWaiting.append(continuation) }
            }
        }
    }

    /// False while a library is being copied, or when `archiveRoot` is no
    /// longer the library the person chose.
    private static func beginFailedPromotion(into archiveRoot: URL, currentArchiveRoot: () -> URL?) -> Bool {
        guard let current = currentArchiveRoot(),
              canonicalURL(current).path == canonicalURL(archiveRoot).path else { return false }
        return MeetingTranscriptFileUpdateSerializer.sync {
            guard mayRetirePrivateAudio(for: archiveRoot.deletingLastPathComponent()) else { return false }
            failedPromotions += 1
            return true
        }
    }

    private static func endFailedPromotion() {
        MeetingTranscriptFileUpdateSerializer.sync {
            failedPromotions -= 1
            guard failedPromotions == 0 else { return }
            migrationsWaiting.forEach { $0.resume() }
            migrationsWaiting = []
        }
    }

    /// `retiring` is the old library, passed once the app switched away from it.
    static func setLibraryMigrationActive(_ active: Bool, retiring oldLibrary: URL? = nil) {
        MeetingTranscriptFileUpdateSerializer.sync {
            migrations += active ? 1 : -1
            migrationGeneration += 1
            if let oldLibrary { retiredLibraries.insert(canonicalURL(oldLibrary).path) }
        }
    }

    /// Under the transcript serializer: whether private audio may be published
    /// into, or deleted on behalf of, this meetings folder right now.
    private static func mayRetirePrivateAudio(for meetingsFolder: URL) -> Bool {
        guard migrations == 0 else { return false }
        let folder = canonicalURL(meetingsFolder)
        guard retiredLibraries.contains(where: { folder.path.hasPrefix($0 + "/") }) else { return true }
        // Someone can switch back to the old library.
        return MeetingStoragePaths.speakerReviewTranscriptsFolder.map { canonicalURL($0).path } == folder.path
    }

    struct PendingTracks {
        let directory: URL
        let transcript: URL
        let generation: Int

        init?(transcript: URL, root: URL) {
            generation = MeetingTranscriptFileUpdateSerializer.sync { migrationGeneration }
            guard let folder = MeetingStoragePaths.pendingAudioDirectory(for: transcript, root: root) else { return nil }
            directory = folder
            self.transcript = transcript
        }

        func commit(_ action: () throws -> Void) throws {
            let archive = MeetingArtifactRenamer.audioDirectoryURL(for: transcript)
            try MeetingTranscriptFileUpdateSerializer.sync(protecting: [transcript]) {
                // A link at either level leads to files that aren't this meeting's.
                guard mayRetirePrivateAudio(for: transcript.deletingLastPathComponent()),
                      generation == migrationGeneration,
                      MeetingStoragePaths.pendingAudioDirectory(for: transcript, root: directory.deletingLastPathComponent()) == directory,
                      isSafeNonSymlinkDirectory(archive.deletingLastPathComponent(), fileManager: .default),
                      isSafeNonSymlinkDirectory(archive, fileManager: .default)
                else { throw CocoaError(.fileNoSuchFile) }
                try action()
            }
        }
    }

    private static let maintenanceFailureLock = NSLock()
    nonisolated(unsafe) private static var maintenanceFailureHandler: ((MeetingAudioMaintenanceFailure) -> Void)? // guarded by maintenanceFailureLock

    static func setMaintenanceFailureHandler(_ handler: ((MeetingAudioMaintenanceFailure) -> Void)?) {
        maintenanceFailureLock.lock()
        maintenanceFailureHandler = handler
        maintenanceFailureLock.unlock()
    }

    static func reportMaintenanceFailure(_ operation: String, _ error: Error) {
        maintenanceFailureLock.lock()
        let handler = maintenanceFailureHandler
        maintenanceFailureLock.unlock()

        let nsError = error as NSError
        handler?(MeetingAudioMaintenanceFailure(
            operation: operation,
            errorDomain: nsError.domain,
            errorCode: nsError.code
        ))
    }

    @discardableResult
    static func processExistingRetainedAudio(
        in meetingsFolder: URL,
        retentionWindow: AudioRetentionWindow? = nil,
        now: Date = Date(),
        fileManager: FileManager = .default,
        converter: MeetingAudioFileConverting = AVFoundationMeetingAudioConverter(),
        validator: MeetingAudioFileValidating = AVFoundationMeetingAudioValidator(),
        playbackMixer: MeetingAudioPlaybackMixing = AVFoundationMeetingAudioPlaybackMixer(),
        pendingRoot: URL = MeetingStoragePaths.pendingAudioRoot,
        playbackMixStagingDirectory: URL = MeetingAudioStorageManager.defaultPlaybackMixStagingDirectory,
        retentionWindowProvider: @Sendable () -> AudioRetentionWindow = { AudioStoragePreferences.deleteAudioAfter() }
    ) async -> MeetingAudioStorageMaintenanceResult {
        beginRetainedAudioMaintenance()
        defer { endRetainedAudioMaintenance() }
        let prunedDirectories = pruneRetainedAudio(
            in: meetingsFolder,
            retentionWindow: retentionWindow,
            now: now,
            fileManager: fileManager,
            retentionWindowProvider: retentionWindowProvider,
            stopOnCancellation: true,
            pendingRoot: pendingRoot
        )

        let owners = pendingOwners(in: meetingsFolder, pendingRoot: pendingRoot,
                                   fileManager: fileManager, stopOnCancellation: true)
        for owner in owners.values {
            restorePendingArchive(for: owner.transcript, pendingRoot: pendingRoot, fileManager: fileManager)
        }
        let directories = audioArchiveDirectoriesWithTranscripts(
            in: meetingsFolder,
            fileManager: fileManager,
            stopOnCancellation: true
        )

        var convertedFiles = 0
        var createdPlaybackMixes = 0
        for (directory, info) in directories {
            guard !Task.isCancelled,
                  isSafeNonSymlinkDirectory(directory.deletingLastPathComponent(), fileManager: fileManager) else { break }
            let transcript = meetingsFolder.appendingPathComponent(String(directory.lastPathComponent.dropLast("_audio".count)))
                .appendingPathExtension("md")
            let ownsPending = owners[info.captureID]?.transcript.lastPathComponent == transcript.lastPathComponent
            let pending = ownsPending ? PendingTracks(transcript: transcript, root: pendingRoot) : nil
            if await createPlaybackMixIfNeeded(
                in: directory,
                pending: pending,
                now: now,
                fileManager: fileManager,
                converter: converter,
                validator: validator,
                playbackMixer: playbackMixer,
                stagingDirectory: playbackMixStagingDirectory
            ) {
                createdPlaybackMixes += 1
            }
            guard !Task.isCancelled,
                  isSafeNonSymlinkDirectory(directory.deletingLastPathComponent(), fileManager: fileManager) else { break }
            convertedFiles += await compressWAVAudio(
                in: directory,
                pending: pending,
                now: now,
                fileManager: fileManager,
                converter: converter,
                validator: validator,
                stopOnCancellation: true
            )
        }

        return MeetingAudioStorageMaintenanceResult(
            scannedDirectories: directories.count,
            convertedFiles: convertedFiles,
            prunedDirectories: prunedDirectories,
            createdPlaybackMixes: createdPlaybackMixes
        )
    }

    /// - Returns: `true` when this pass changed the saved meeting's on-disk audio
    ///   files (a playback mix was created, a WAV was recompressed to M4A, or
    ///   retained audio was pruned). Home caches audio URLs at scan time, so the
    ///   caller uses this to decide whether to broadcast a capture-changed signal.
    @discardableResult
    static func processSavedTranscript(
        at transcriptURL: URL,
        retentionWindow: AudioRetentionWindow? = nil,
        now: Date = Date(),
        fileManager: FileManager = .default,
        converter: MeetingAudioFileConverting = AVFoundationMeetingAudioConverter(),
        validator: MeetingAudioFileValidating = AVFoundationMeetingAudioValidator(),
        playbackMixer: MeetingAudioPlaybackMixing = AVFoundationMeetingAudioPlaybackMixer(),
        pendingRoot: URL = MeetingStoragePaths.pendingAudioRoot,
        playbackMixStagingDirectory: URL = MeetingAudioStorageManager.defaultPlaybackMixStagingDirectory,
        retentionWindowProvider: @Sendable () -> AudioRetentionWindow = { AudioStoragePreferences.deleteAudioAfter() },
        prunesLibrary: @Sendable () -> Bool = { true }
    ) async -> Bool {
        beginRetainedAudioMaintenance()
        defer { endRetainedAudioMaintenance() }
        // "Transcribe again" can save over a sync app's conflicted copy, which
        // must not take the original's audio. Reads the library's transcripts
        // only while this meeting has private audio.
        let audioDirectory = MeetingArtifactRenamer.audioDirectoryURL(for: transcriptURL)
        let privateFolder = MeetingStoragePaths.pendingAudioDirectory(for: transcriptURL, root: pendingRoot)
        let ownsPending = privateFolder != nil && pendingOwners(
            in: transcriptURL.deletingLastPathComponent(), pendingRoot: pendingRoot, fileManager: fileManager
        ).values.contains { $0.transcript.lastPathComponent == transcriptURL.lastPathComponent }
        if ownsPending {
            restorePendingArchive(for: transcriptURL, pendingRoot: pendingRoot, fileManager: fileManager)
        }
        let pending = ownsPending ? PendingTracks(transcript: transcriptURL, root: pendingRoot) : nil
        let didMix = await createPlaybackMixIfNeeded(
            in: audioDirectory,
            pending: pending,
            now: now,
            fileManager: fileManager,
            converter: converter,
            validator: validator,
            playbackMixer: playbackMixer,
            stagingDirectory: playbackMixStagingDirectory
        )
        let convertedCount = await compressWAVAudio(
            in: audioDirectory,
            pending: pending,
            now: now,
            fileManager: fileManager,
            converter: converter,
            validator: validator
        )

        let prunedCount = !prunesLibrary() ? 0 : pruneRetainedAudio(
            in: transcriptURL.deletingLastPathComponent(),
            retentionWindow: retentionWindow,
            now: now,
            fileManager: fileManager,
            retentionWindowProvider: retentionWindowProvider,
            pendingRoot: pendingRoot
        )

        return didMix || convertedCount > 0 || prunedCount > 0
    }

    @discardableResult
    static func pruneRetainedAudio(
        in meetingsFolder: URL,
        retentionWindow: AudioRetentionWindow? = nil,
        now: Date = Date(),
        fileManager: FileManager = .default,
        retentionWindowProvider: @Sendable () -> AudioRetentionWindow = { AudioStoragePreferences.deleteAudioAfter() },
        stopOnCancellation: Bool = false,
        pendingRoot: URL = MeetingStoragePaths.pendingAudioRoot,
        dontKeep: MeetingDontKeepAudioContext? = nil
    ) -> Int {
        // An explicit window is an already-confirmed purge. Automatic callers
        // omit it and authorize each deletion from the current preference.
        // This early read only avoids an inventory when no deletion is due.
        guard (!stopOnCancellation || !Task.isCancelled),
              (retentionWindow ?? retentionWindowProvider()).days != nil else { return 0 }

        var directories = audioArchiveDirectoriesWithTranscripts(
            in: meetingsFolder,
            fileManager: fileManager,
            stopOnCancellation: stopOnCancellation
        )
        // Private tracks follow the setting even when the library folder that
        // should point at them is gone.
        let owners = pendingOwners(in: meetingsFolder, pendingRoot: pendingRoot,
                                   fileManager: fileManager, stopOnCancellation: stopOnCancellation)
        let listed = Set(directories.map(\.directory.lastPathComponent))
        for owner in owners.values {
            let directory = MeetingArtifactRenamer.audioDirectoryURL(for: owner.transcript)
            if !listed.contains(directory.lastPathComponent) {
                directories.append((directory: directory, transcript: owner.info))
            }
        }
        guard !directories.isEmpty else { return 0 }

        // Pre-filter against the current retention cutoff before taking the
        // per-transcript serializer lock and re-reading frontmatter. Expired
        // candidates still perform the authoritative re-read inside the lock.
        let prefilterWindow = retentionWindow ?? retentionWindowProvider()
        guard let prefilterDays = prefilterWindow.days,
              let prefilterCutoff = Calendar.current.date(byAdding: .day, value: -prefilterDays, to: now) else {
            return 0
        }

        var removedCount = 0
        // Read once, and only when something is due.
        lazy var transcriptsByID = transcriptsByCaptureID(
            in: meetingsFolder, fileManager: fileManager, stopOnCancellation: stopOnCancellation)
        for (directory, scanned) in directories {
            if stopOnCancellation, Task.isCancelled { break }
            guard !scanned.isStarred else { continue }
            let stem = String(directory.lastPathComponent.dropLast("_audio".count))
            let transcriptURL = meetingsFolder.appendingPathComponent(stem).appendingPathExtension("md")
            // Past the window audio goes; "Don't keep" may also take a done meeting's sooner.
            let earlyAnswers = scanned.referenceDate < prefilterCutoff ? nil : dontKeepEarlyAnswers(
                transcriptURL: transcriptURL, captureID: scanned.captureID, window: prefilterWindow, context: dontKeep)
            guard scanned.referenceDate < prefilterCutoff || earlyAnswers != nil else { continue }
            // A star on a conflicted copy keeps the recording too, wherever
            // conversion has put it. No list means no permission to delete.
            guard let sameMeeting = transcriptsByID?[scanned.captureID] else { continue }
            // Star changes, identity checks and deletion share the same queue.
            // The initial inventory is only a candidate list, never permission
            // to delete after a user has changed that transcript.
            let removed = try? MeetingTranscriptFileUpdateSerializer.sync(protecting: [transcriptURL]) {
                guard isSafeNonSymlinkDirectory(meetingsFolder, fileManager: fileManager),
                      let current = transcriptInfo(forAudioDirectory: directory,
                        meetingsFolder: meetingsFolder, fileManager: fileManager),
                      current.captureID == scanned.captureID, !current.isStarred,
                      // One that was renamed since the list was read may be
                      // starred under its new name, so wait for the next pass.
                      sameMeeting.allSatisfy({ match in
                          let info = transcriptInfo(forAudioDirectory: MeetingArtifactRenamer.audioDirectoryURL(for: match.url),
                                                    meetingsFolder: meetingsFolder, fileManager: fileManager)
                          return info?.captureID == current.captureID && info?.isStarred == false
                      }) else { return false }
                let window = retentionWindow ?? retentionWindowProvider()
                guard let days = window.days,
                      let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: now) else { return false }
                if current.referenceDate >= cutoff {
                    guard window.deletesOnceDone, let earlyAnswers, let dontKeep,
                          dontKeepStillReady(transcriptURL: transcriptURL, captureID: current.captureID,
                                             answers: earlyAnswers, context: dontKeep) else { return false }
                }
                // Never follow a symlinked audio folder out of the library.
                let libraryFolderIsSafe = isSafeNonSymlinkDirectory(
                    meetingsFolder.appendingPathComponent("audio", isDirectory: true), fileManager: fileManager)
                let mayDeletePending = owners[current.captureID]?.transcript.lastPathComponent == transcriptURL.lastPathComponent
                    && mayRetirePrivateAudio(for: meetingsFolder)
                guard performingAudioDeletion({
                    var removed = libraryFolderIsSafe && pruneManagedAudioFiles(in: directory, fileManager: fileManager)
                    if mayDeletePending, let pending = MeetingStoragePaths.pendingAudioDirectory(for: transcriptURL, root: pendingRoot) {
                        removed = pruneManagedAudioFiles(in: pending, fileManager: fileManager) || removed
                        _ = rmdir(pending.path)
                    }
                    return removed
                }) else { return false }
                if libraryFolderIsSafe, isDirectoryEmpty(directory, fileManager: fileManager) {
                    try? fileManager.removeItem(at: directory)
                }
                return true
            }
            if removed == true { removedCount += 1 }
        }

        return removedCount
    }

    private static func pruneManagedAudioFiles(in audioDirectory: URL, fileManager: FileManager) -> Bool {
        guard isSafeNonSymlinkDirectory(audioDirectory, fileManager: fileManager) else { return false }
        guard let files = try? fileManager.contentsOfDirectory(
            at: audioDirectory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        ) else {
            return false
        }

        var removedAny = false
        for file in files where isManagedRetainedAudioFile(file, fileManager: fileManager)
            || isImportedRecordingPayload(file) || isTranscriptedTemporaryAudioFileName(file) {
            do {
                try fileManager.removeItem(at: file)
                removedAny = true
            } catch {
                reportMaintenanceFailure("retention_prune", error)
                continue
            }
        }

        return removedAny
    }

    /// Mixes the mic and system tracks into `playback.m4a`. The uncompressed
    /// mix is built in `stagingDirectory`, outside the capture library, and
    /// only the finished M4A lands next to the meeting. If compression fails,
    /// the WAV waits in `stagingDirectory` and a later pass compresses it
    /// again, so no `playback.wav` is written into the library. Meanwhile
    /// playback uses the separate mic and system tracks.
    @discardableResult
    static func createPlaybackMixIfNeeded(
        in audioDirectory: URL,
        pending: PendingTracks? = nil,
        now: Date = Date(),
        fileManager: FileManager = .default,
        converter: MeetingAudioFileConverting = AVFoundationMeetingAudioConverter(),
        validator: MeetingAudioFileValidating = AVFoundationMeetingAudioValidator(),
        playbackMixer: MeetingAudioPlaybackMixing = AVFoundationMeetingAudioPlaybackMixer(),
        stagingDirectory: URL = MeetingAudioStorageManager.defaultPlaybackMixStagingDirectory
    ) async -> Bool {
        guard isSafeNonSymlinkDirectory(audioDirectory, fileManager: fileManager) else { return false }
        removeStaleTemporaryAudioFiles(in: audioDirectory, now: now, fileManager: fileManager)
        // A crash mid-mix leaves its WAV here; same six-hour rule as the library.
        removeStaleTemporaryAudioFiles(in: stagingDirectory, now: now, fileManager: fileManager)

        let playbackWAVURL = audioDirectory.appendingPathComponent("playback.wav")
        let playbackM4AURL = audioDirectory.appendingPathComponent("playback.m4a")
        if validator.isUsableAudioFile(at: playbackM4AURL, fileManager: fileManager)
            || validator.isUsableAudioFile(at: playbackWAVURL, fileManager: fileManager) {
            return false
        }

        guard let microphoneURL = firstRetainedAudioFile(
            named: "microphone",
            in: audioDirectory,
            pending: pending,
            validator: validator,
            fileManager: fileManager
        ), let systemURL = firstRetainedAudioFile(
            named: "system_audio",
            in: audioDirectory,
            pending: pending,
            validator: validator,
            fileManager: fileManager
        ) else {
            return false
        }

        // One kept mix per meeting, named after its folder, so a later pass
        // finds it and compresses it again instead of mixing once more.
        let keptURL = stagingDirectory.appendingPathComponent(
            ".playback-kept-\(Self.stagingKey(for: pending?.directory ?? audioDirectory)).wav"
        )
        let stagedName = ".playback-\(UUID().uuidString).wav"
        var stagedURL = stagingDirectory.appendingPathComponent(stagedName)
        var stagedIsKept = false
        defer { if !stagedIsKept { try? fileManager.removeItem(at: stagedURL) } }

        if validator.isUsableAudioFile(at: keptURL, fileManager: fileManager) {
            stagedURL = keptURL
            stagedIsKept = true
        } else {
            do {
                try fileManager.createDirectory(
                    at: stagingDirectory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                try await playbackMixer.createPlaybackWAV(
                    microphoneURL: microphoneURL,
                    systemURL: systemURL,
                    destinationURL: stagedURL,
                    fileManager: fileManager
                )
                guard validator.isUsableAudioFile(at: stagedURL, fileManager: fileManager) else {
                    throw MeetingAudioStorageError.emptyConvertedFile
                }
            } catch {
                reportMaintenanceFailure("playback_mix", error)
                return false
            }
        }

        if await convertWAVToM4AAtomically(
            sourceURL: stagedURL,
            destinationURL: playbackM4AURL,
            pending: pending,
            fileManager: fileManager,
            converter: converter,
            validator: validator
        ) {
            // An unusable leftover would otherwise outlive the good mix.
            try? fileManager.removeItem(at: playbackWAVURL)
            if stagedIsKept { try? fileManager.removeItem(at: keptURL) }
            return true
        }

        // Compression failed. Keep the mix in the staging folder, never in the
        // library, which may sync. The six-hour cleanup removes it if no later
        // pass succeeds; the next pass then mixes again from the tracks.
        if !stagedIsKept {
            do {
                if fileManager.fileExists(atPath: keptURL.path) {
                    try fileManager.removeItem(at: keptURL)
                }
                try fileManager.moveItem(at: stagedURL, to: keptURL)
                fileManager.restrictFileToOwnerOnly(at: keptURL)
            } catch {
                reportMaintenanceFailure("playback_mix", error)
            }
        }
        return false
    }

    /// A stable name suffix for a meeting's audio folder, shaped like the
    /// UUID in `.playback-<UUID>.wav`, so the six-hour stale cleanup removes
    /// a kept mix that no later pass compressed.
    private static func stagingKey(for audioDirectory: URL) -> String {
        func fnv(_ bytes: [UInt8], seed: UInt64) -> UInt64 {
            var hash = seed
            for byte in bytes {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01b3
            }
            return hash
        }
        let path = Array(audioDirectory.standardizedFileURL.path.utf8)
        let hex = String(format: "%016llx%016llx", fnv(path, seed: 0xcbf2_9ce4_8422_2325), fnv(path, seed: 0x8422_2325_cbf2_9ce4))
        let c = Array(hex)
        return String(c[0..<8]) + "-" + String(c[8..<12]) + "-" + String(c[12..<16]) + "-"
            + String(c[16..<20]) + "-" + String(c[20..<32])
    }

    @discardableResult
    static func compressWAVAudio(
        in audioDirectory: URL,
        pending: PendingTracks? = nil,
        now: Date = Date(),
        fileManager: FileManager = .default,
        converter: MeetingAudioFileConverting = AVFoundationMeetingAudioConverter(),
        validator: MeetingAudioFileValidating = AVFoundationMeetingAudioValidator(),
        stopOnCancellation: Bool = false
    ) async -> Int {
        guard isSafeNonSymlinkDirectory(audioDirectory, fileManager: fileManager) else { return 0 }
        removeStaleTemporaryAudioFiles(in: audioDirectory, now: now, fileManager: fileManager)

        guard let files = try? fileManager.contentsOfDirectory(
            at: audioDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }

        restrictRetainedM4AFiles(files, fileManager: fileManager)

        var convertedCount = 0
        if let pending { removeStaleTemporaryAudioFiles(in: pending.directory, now: now, fileManager: fileManager) }
        defer {
            if let pending, rmdir(pending.directory.path) == 0 {
                // Avoid re-reading frontmatter during Home scans when no jobs remain.
                _ = rmdir(pending.directory.deletingLastPathComponent().path)
            }
        }
        for sourceURL in files + pendingTracks(in: pending, fileManager: fileManager) {
            if stopOnCancellation, Task.isCancelled { break }
            guard isWAVFile(sourceURL, fileManager: fileManager),
                  isManagedRetainedAudioFile(sourceURL, fileManager: fileManager) else { continue }
            let destinationURL = audioDirectory.appendingPathComponent(sourceURL.deletingPathExtension().lastPathComponent)
                .appendingPathExtension("m4a")

            if validator.isCompleteReplacement(at: destinationURL, for: sourceURL, fileManager: fileManager) {
                let adopt = {
                    fileManager.restrictFileToOwnerOnly(at: destinationURL)
                    try? fileManager.removeItem(at: sourceURL)
                }
                if let pending { try? pending.commit(adopt) } else { adopt() }
                continue
            }

            if await convertWAVToM4AAtomically(
                sourceURL: sourceURL,
                destinationURL: destinationURL,
                pending: pending,
                fileManager: fileManager,
                converter: converter,
                validator: validator
            ) {
                try? fileManager.removeItem(at: sourceURL)
                convertedCount += 1
            }
        }

        return convertedCount
    }

    /// Convert `sourceURL` (a WAV) into `destinationURL` (an `.m4a`) atomically.
    /// Returns whether `destinationURL` now holds the validated M4A. The
    /// caller owns whether to delete or retain `sourceURL`.
    private static func convertWAVToM4AAtomically(
        sourceURL: URL,
        destinationURL: URL,
        pending: PendingTracks?,
        fileManager: FileManager,
        converter: MeetingAudioFileConverting,
        validator: MeetingAudioFileValidating
    ) async -> Bool {
        do {
            let encoded = try await encodeM4A(from: sourceURL, stem: destinationURL.deletingPathExtension().lastPathComponent,
                                              fileManager: fileManager, converter: converter, validator: validator)
            try publishM4A(encoded, to: destinationURL, replacing: sourceURL, pending: pending,
                           fileManager: fileManager, validator: validator)
            return true
        } catch {
            reportMaintenanceFailure("wav_to_m4a", error)
            return false
        }
    }

    /// Encodes beside the source under a hidden name and validates the result.
    private static func encodeM4A(
        from sourceURL: URL,
        stem: String,
        fileManager: FileManager,
        converter: MeetingAudioFileConverting,
        validator: MeetingAudioFileValidating
    ) async throws -> URL {
        let tempURL = sourceURL.deletingLastPathComponent()
            .appendingPathComponent(".\(stem)-\(UUID().uuidString)").appendingPathExtension("m4a")
        do {
            try await converter.convertWAVToM4A(sourceURL: sourceURL, destinationURL: tempURL)
            guard validator.isCompleteReplacement(at: tempURL, for: sourceURL, fileManager: fileManager) else {
                throw MeetingAudioStorageError.emptyConvertedFile
            }
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
            return tempURL
        } catch {
            try? fileManager.removeItem(at: tempURL)
            throw error
        }
    }

    /// Renames the encoded file into place, replacing what is there. Across
    /// volumes, copies it under a hidden name and validates the copy before
    /// the rename. `encodedURL` is gone afterwards either way.
    private static func publishM4A(
        _ encodedURL: URL,
        to destinationURL: URL,
        replacing sourceURL: URL,
        pending: PendingTracks? = nil,
        fileManager: FileManager,
        validator: MeetingAudioFileValidating
    ) throws {
        defer { try? fileManager.removeItem(at: encodedURL) }
        let audioDirectory = destinationURL.deletingLastPathComponent()
        guard isSafeNonSymlinkDirectory(audioDirectory, fileManager: fileManager),
              isSafeNonSymlinkDirectory(audioDirectory.deletingLastPathComponent(), fileManager: fileManager),
              fileManager.fileExists(atPath: sourceURL.path) else { throw CocoaError(.fileNoSuchFile) }
        func publish(_ url: URL) throws {
            let install = {
                guard rename(url.path, destinationURL.path) == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
            }
            if let pending { try pending.commit(install) } else { try install() }
        }
        do {
            try publish(encodedURL)
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(EXDEV) {
            let copy = audioDirectory.appendingPathComponent(encodedURL.lastPathComponent)
            defer { try? fileManager.removeItem(at: copy) }
            try fileManager.copyItem(at: encodedURL, to: copy)
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
            guard validator.isCompleteReplacement(at: copy, for: sourceURL, fileManager: fileManager) else {
                throw MeetingAudioStorageError.conversionFailed
            }
            try publish(copy)
        }
    }

    /// Encodes a failed meeting's WAVs in private storage, then publishes them
    /// into the library and repoints the retry row as one step. A library copy
    /// waits for that step, and a row is never split between two places.
    /// `currentArchiveRoot` is asked again right before publishing; nil means
    /// the chosen library is unavailable, so the private audio stays put.
    @discardableResult
    static func compressFailedTranscriptionAudio(
        candidates: [FailedMeetingAudioCompressionCandidate],
        audioArchiveRoot: URL,
        pendingRoot: URL? = nil,
        now: Date = Date(),
        fileManager: FileManager = .default,
        converter: MeetingAudioFileConverting = AVFoundationMeetingAudioConverter(),
        validator: MeetingAudioFileValidating = AVFoundationMeetingAudioValidator(),
        currentArchiveRoot: (@Sendable () -> URL?)? = nil,
        persistUpdate: (FailedMeetingAudioCompressionUpdate) async -> Bool
    ) async -> FailedMeetingAudioCompressionResult {
        var scannedEntries = 0
        var convertedFiles = 0
        var updatedEntries = 0

        for candidate in candidates {
            guard !Task.isCancelled else { break }
            guard failedAudioCandidateIsArchiveOwned(
                candidate,
                audioArchiveRoot: audioArchiveRoot,
                pendingRoot: pendingRoot,
                fileManager: fileManager
            ) else {
                continue
            }

            scannedEntries += 1
            let tracks = [candidate.micAudioURL, candidate.systemAudioURL].compactMap { $0 }
            var promotions: [URL: FailedAudioPromotion] = [:]
            for track in tracks where promotions[track] == nil {
                promotions[track] = await prepareFailedAudioPromotion(
                    track, audioArchiveRoot: audioArchiveRoot, now: now,
                    fileManager: fileManager, converter: converter, validator: validator
                )
            }
            defer {
                for encoded in promotions.values.compactMap(\.encodedURL) { try? fileManager.removeItem(at: encoded) }
            }
            // A partial handoff would split one retry across the local Mac
            // and a removable library. Commit the pair together.
            let staysPrivate = tracks.contains { track in
                promotions[track] == nil && pendingRoot.map { isFile(track, containedIn: $0) } == true
            }
            guard !Task.isCancelled else { break }
            guard !promotions.isEmpty, !staysPrivate,
                  beginFailedPromotion(into: audioArchiveRoot, currentArchiveRoot: currentArchiveRoot ?? { audioArchiveRoot })
            else { continue }
            defer { endFailedPromotion() }

            var published: [URL] = []
            var didPersist = false
            do {
                for promotion in promotions.values {
                    try installFailedAudio(promotion, audioArchiveRoot: audioArchiveRoot, fileManager: fileManager, validator: validator)
                    if promotion.encodedURL != nil { published.append(promotion.destinationURL) }
                }
                // Cancelled during a slow copy: roll back like a refused update.
                if !Task.isCancelled {
                    didPersist = await persistUpdate(FailedMeetingAudioCompressionUpdate(
                        id: candidate.id,
                        micAudioURL: promotions[candidate.micAudioURL]?.destinationURL ?? candidate.micAudioURL,
                        systemAudioURL: candidate.systemAudioURL.map { promotions[$0]?.destinationURL ?? $0 }
                    ))
                }
            } catch {
                reportMaintenanceFailure("failed_audio_compress", error)
            }

            if didPersist {
                for promotion in promotions.values {
                    try? fileManager.removeItem(at: promotion.sourceURL)
                    _ = rmdir(promotion.sourceURL.deletingLastPathComponent().path)
                }
                convertedFiles += published.count
                updatedEntries += 1
            } else {
                for url in published { try? fileManager.removeItem(at: url) }
                for promotion in promotions.values {
                    // Only when empty: a WAV that already lived here stays.
                    _ = rmdir(promotion.destinationURL.deletingLastPathComponent().path)
                }
            }
        }

        return FailedMeetingAudioCompressionResult(
            scannedEntries: scannedEntries,
            convertedFiles: convertedFiles,
            updatedEntries: updatedEntries
        )
    }

    private static func removeStaleTemporaryAudioFiles(
        in audioDirectory: URL,
        now: Date = Date(),
        fileManager: FileManager = .default
    ) {
        guard isSafeNonSymlinkDirectory(audioDirectory, fileManager: fileManager) else { return }
        guard let files = try? fileManager.contentsOfDirectory(
            at: audioDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: []
        ) else {
            return
        }

        for file in files where isStaleTemporaryAudioFile(
            file,
            now: now,
            minimumAge: staleTemporaryAudioAge,
            fileManager: fileManager
        ) {
            do {
                try fileManager.removeItem(at: file)
            } catch {
                reportMaintenanceFailure("stale_temp_cleanup", error)
                continue
            }
        }
    }

    private static func isWAVFile(_ url: URL, fileManager: FileManager) -> Bool {
        guard url.pathExtension.localizedCaseInsensitiveCompare("wav") == .orderedSame else { return false }
        guard !isSymbolicLink(url, fileManager: fileManager) else { return false }
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
        return values?.isRegularFile == true
    }

    private static func isManagedRetainedAudioFile(_ url: URL, fileManager: FileManager) -> Bool {
        let ext = url.pathExtension
        guard ext.caseInsensitiveCompare("wav") == .orderedSame
            || ext.caseInsensitiveCompare("m4a") == .orderedSame else {
            return false
        }
        guard !isSymbolicLink(url, fileManager: fileManager) else { return false }
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
        guard values?.isRegularFile == true else { return false }
        let stem = url.deletingPathExtension().lastPathComponent
        return managedAudioStems.contains { managedStem in
            if stem == managedStem { return true }
            guard stem.hasPrefix(managedStem) else { return false }
            let rest = stem.dropFirst(managedStem.count)
            guard rest.first == "-", rest.count >= 2 else { return false }
            return rest.dropFirst().utf8.allSatisfy { $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }
        }
    }

    private static func pendingTracks(in pending: PendingTracks?, fileManager: FileManager) -> [URL] {
        guard let pending = pending?.directory, isSafeNonSymlinkDirectory(pending, fileManager: fileManager),
              let files = try? fileManager.contentsOfDirectory(at: pending, includingPropertiesForKeys: nil,
                                                               options: [.skipsHiddenFiles]) else { return [] }
        return files.filter { isWAVFile($0, fileManager: fileManager) }
    }

    private static func firstRetainedAudioFile(
        named stem: String,
        in audioDirectory: URL,
        pending: PendingTracks?,
        validator: MeetingAudioFileValidating,
        fileManager: FileManager
    ) -> URL? {
        guard let files = try? fileManager.contentsOfDirectory(
            at: audioDirectory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let candidates = (files + pendingTracks(in: pending, fileManager: fileManager))
            .filter { url in
                url.deletingPathExtension().lastPathComponent == stem
                    && isManagedRetainedAudioFile(url, fileManager: fileManager)
            }
            .sorted { lhs, rhs in
                retainedAudioFileSortKey(lhs) < retainedAudioFileSortKey(rhs)
            }

        return candidates.first { url in
            validator.isUsableAudioFile(at: url, fileManager: fileManager)
        } ?? candidates.first
    }

    private static func retainedAudioFileSortKey(_ url: URL) -> String {
        let extensionRank: String
        switch url.pathExtension.lowercased() {
        case "wav":
            extensionRank = "0"
        case "m4a":
            extensionRank = "1"
        default:
            extensionRank = "2"
        }
        return "\(extensionRank)-\(url.lastPathComponent)"
    }

    private static func restrictRetainedM4AFiles(_ files: [URL], fileManager: FileManager) {
        for file in files where file.pathExtension.localizedCaseInsensitiveCompare("m4a") == .orderedSame
            && isManagedRetainedAudioFile(file, fileManager: fileManager) {
            fileManager.restrictFileToOwnerOnly(at: file)
        }
    }

    private struct FailedAudioPromotion {
        let sourceURL: URL
        let destinationURL: URL
        /// Nil when the library already holds a complete M4A of the source.
        let encodedURL: URL?
    }

    private static func failedAudioCandidateIsArchiveOwned(
        _ candidate: FailedMeetingAudioCompressionCandidate,
        audioArchiveRoot: URL,
        pendingRoot: URL?,
        fileManager: FileManager
    ) -> Bool {
        var urls = [candidate.micAudioURL]
        if let systemAudioURL = candidate.systemAudioURL {
            urls.append(systemAudioURL)
        }
        return urls.allSatisfy { url in
            isManagedFailedAudioFile(url, audioArchiveRoot: audioArchiveRoot, fileManager: fileManager)
                || pendingRoot.map { isManagedFailedAudioFile(url, audioArchiveRoot: $0, fileManager: fileManager) } == true
        }
    }

    /// Everything that can take a while, without touching the library. Nil
    /// when there is nothing to convert or the conversion failed.
    private static func prepareFailedAudioPromotion(
        _ sourceURL: URL,
        audioArchiveRoot: URL,
        now: Date,
        fileManager: FileManager,
        converter: MeetingAudioFileConverting,
        validator: MeetingAudioFileValidating
    ) async -> FailedAudioPromotion? {
        let audioDirectory = sourceURL.deletingLastPathComponent()
        removeStaleTemporaryAudioFiles(in: audioDirectory, now: now, fileManager: fileManager)

        guard isWAVFile(sourceURL, fileManager: fileManager) else {
            if sourceURL.pathExtension.localizedCaseInsensitiveCompare("m4a") == .orderedSame,
               isManagedFailedAudioPayloadFile(sourceURL, fileManager: fileManager) {
                fileManager.restrictFileToOwnerOnly(at: sourceURL)
            }
            return nil
        }

        let stem = sourceURL.deletingPathExtension().lastPathComponent
        let destinationURL = audioArchiveRoot
            .appendingPathComponent(audioDirectory.lastPathComponent, isDirectory: true)
            .appendingPathComponent(stem).appendingPathExtension("m4a")
        if validator.isCompleteReplacement(at: destinationURL, for: sourceURL, fileManager: fileManager) {
            return FailedAudioPromotion(sourceURL: sourceURL, destinationURL: destinationURL, encodedURL: nil)
        }
        do {
            let encoded = try await encodeM4A(from: sourceURL, stem: stem, fileManager: fileManager,
                                              converter: converter, validator: validator)
            return FailedAudioPromotion(sourceURL: sourceURL, destinationURL: destinationURL, encodedURL: encoded)
        } catch {
            reportMaintenanceFailure("failed_audio_compress", error)
            return nil
        }
    }

    private static func installFailedAudio(
        _ promotion: FailedAudioPromotion,
        audioArchiveRoot: URL,
        fileManager: FileManager,
        validator: MeetingAudioFileValidating
    ) throws {
        let directory = promotion.destinationURL.deletingLastPathComponent()
        for folder in [audioArchiveRoot, directory] {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
            guard isSafeNonSymlinkDirectory(folder, fileManager: fileManager) else {
                throw CocoaError(.fileWriteFileExists)
            }
        }
        if let encoded = promotion.encodedURL {
            try publishM4A(encoded, to: promotion.destinationURL, replacing: promotion.sourceURL,
                           fileManager: fileManager, validator: validator)
        } else {
            // Checked again: minutes of encoding the other track may have passed.
            guard validator.isCompleteReplacement(at: promotion.destinationURL, for: promotion.sourceURL,
                                                  fileManager: fileManager) else { throw CocoaError(.fileNoSuchFile) }
            fileManager.restrictFileToOwnerOnly(at: promotion.destinationURL)
        }
    }

    private static func isManagedFailedAudioFile(
        _ url: URL,
        audioArchiveRoot: URL,
        fileManager: FileManager
    ) -> Bool {
        guard isManagedFailedAudioPayloadFile(url, fileManager: fileManager) else { return false }
        let directory = url.deletingLastPathComponent()
        guard directory.lastPathComponent.hasPrefix("Failed_"),
              directory.lastPathComponent.hasSuffix("_audio"),
              isSafeNonSymlinkDirectory(directory, fileManager: fileManager) else {
            return false
        }
        return isFile(directory, containedIn: audioArchiveRoot)
    }

    private static func isManagedFailedAudioPayloadFile(_ url: URL, fileManager: FileManager) -> Bool {
        if isManagedRetainedAudioFile(url, fileManager: fileManager) {
            return true
        }
        guard ["wav", "m4a"].contains(where: { url.pathExtension.localizedCaseInsensitiveCompare($0) == .orderedSame }) else {
            return false
        }
        guard !isSymbolicLink(url, fileManager: fileManager) else { return false }
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
        guard values?.isRegularFile == true else { return false }
        // Prefix match, shared with the pipeline: the archiver can suffix a
        // colliding placeholder (`microphone_placeholder-2.wav`), and an exact
        // stem would then treat the whole directory as not-ours.
        return FailedTranscription.isMicrophonePlaceholder(url)
    }

    private static func isStaleTemporaryAudioFile(
        _ url: URL,
        now: Date,
        minimumAge: TimeInterval,
        fileManager: FileManager
    ) -> Bool {
        guard isTranscriptedTemporaryAudioFileName(url) else { return false }
        guard !isSymbolicLink(url, fileManager: fileManager) else { return false }
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
        guard values?.isRegularFile == true, let modified = values?.contentModificationDate else {
            return false
        }
        return now.timeIntervalSince(modified) >= max(0, minimumAge)
    }

    private static func isTranscriptedTemporaryAudioFileName(_ url: URL) -> Bool {
        guard ["m4a", "wav"].contains(where: { url.pathExtension.localizedCaseInsensitiveCompare($0) == .orderedSame }) else {
            return false
        }
        let hiddenStem = url.deletingPathExtension().lastPathComponent
        guard hiddenStem.hasPrefix(".") else { return false }
        let stem = String(hiddenStem.dropFirst())
        guard stem.count > 37 else { return false }
        let separatorIndex = stem.index(stem.endIndex, offsetBy: -37)
        guard stem[separatorIndex] == "-" else { return false }
        let uuidString = String(stem.suffix(36))
        return UUID(uuidString: uuidString) != nil
    }

    static func isSafeNonSymlinkDirectory(_ url: URL, fileManager: FileManager) -> Bool {
        var status = stat()
        if lstat(url.path, &status) == 0 {
            let mode = status.st_mode & S_IFMT
            if mode == S_IFLNK { return false }
            if fileManager === FileManager.default { return mode == S_IFDIR }
        } else if isSymbolicLink(url, fileManager: fileManager) {
            return false
        }
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private static func isSymbolicLink(_ url: URL, fileManager: FileManager) -> Bool {
        var status = stat()
        if lstat(url.path, &status) == 0 {
            return (status.st_mode & S_IFMT) == S_IFLNK
        }

        let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey])
        return values?.isSymbolicLink == true
    }

    private static func isFile(_ fileURL: URL, containedIn directoryURL: URL) -> Bool {
        let filePath = canonicalURL(fileURL).path
        let directoryPath = canonicalURL(directoryURL).path
        let normalizedDirectoryPath = directoryPath.hasSuffix("/") ? directoryPath : directoryPath + "/"
        return filePath == directoryPath || filePath.hasPrefix(normalizedDirectoryPath)
    }

    private static func canonicalURL(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }
}
