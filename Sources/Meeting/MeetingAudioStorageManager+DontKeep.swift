import Foundation
import UniformTypeIdentifiers
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

/// "Don't keep" in `pruneRetainedAudio`: besides the 7-day fallback every
/// timed window has, a meeting's audio may go as soon as its transcript is
/// final and its speakers are done (`MeetingDontKeepAudioPolicy`).
///
/// The decision is taken twice. First outside the transcript serializer,
/// where the people database is read (never under the serializer: speaker
/// edits take the database first and the transcript second). Then again
/// under the serializer with the same voice answers, from a fresh read, so a
/// transcript that changed in between (a new waiting voice, a replacement,
/// a lost star) keeps its audio.
extension MeetingAudioStorageManager {
    /// Outside the serializer: the voice answers that make this meeting ready
    /// for early deletion, or nil to leave it for the fallback.
    static func dontKeepEarlyAnswers(
        transcriptURL: URL,
        captureID: UUID,
        window: AudioRetentionWindow,
        context: MeetingDontKeepAudioContext?
    ) -> MeetingDontKeepAudioPolicy.VoiceAnswers? {
        guard window.deletesOnceDone, let context,
              let markdown = readWholeTranscript(at: transcriptURL),
              let waiting = MeetingDontKeepAudioPolicy.waitingVoiceIDs(in: markdown) else {
            return nil
        }
        // A skipped call is dismissed whatever its voices' state; no lookup.
        let callKey = SpeakerReviewSkippedCalls.key(transcriptId: captureID, transcriptURL: transcriptURL)
        let isSkipped = context.skippedCallKeys.contains(callKey)
        guard let stillWaiting = waiting.isEmpty || isSkipped ? Set<UUID>() : context.waitingSavedVoices(waiting) else {
            return nil
        }
        let answers = MeetingDontKeepAudioPolicy.VoiceAnswers(checked: waiting, waiting: stillWaiting.intersection(waiting))
        let readiness = MeetingDontKeepAudioPolicy.readiness(
            markdown: markdown,
            transcriptURL: transcriptURL,
            expectedCaptureID: captureID,
            answers: answers,
            skippedCallKeys: context.skippedCallKeys
        )
        return readiness == .ready ? answers : nil
    }

    /// Under the serializer: the same verdict from a fresh read, using only
    /// the answers gathered outside it.
    static func dontKeepStillReady(
        transcriptURL: URL,
        captureID: UUID,
        answers: MeetingDontKeepAudioPolicy.VoiceAnswers,
        context: MeetingDontKeepAudioContext
    ) -> Bool {
        guard SpeakerAnswersGeneration.isUnchanged(since: context.answersGeneration),
              let markdown = readWholeTranscript(at: transcriptURL),
              MeetingDontKeepAudioPolicy.readiness(
                  markdown: markdown,
                  transcriptURL: transcriptURL,
                  expectedCaptureID: captureID,
                  answers: answers,
                  skippedCallKeys: context.skippedCallKeys
              ) == .ready else { return false }
        // Checked again last, right before the deletion it admits.
        return SpeakerAnswersGeneration.isUnchanged(since: context.answersGeneration)
    }

    /// The whole transcript as strict UTF-8, or nil when it isn't a regular
    /// file (symlinks aren't followed), can't be read in full, or is larger
    /// than the policy reads.
    private static func readWholeTranscript(at url: URL) -> String? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0, st.st_size <= MeetingDontKeepAudioPolicy.maximumTranscriptBytes else {
            return nil
        }
        let size = Int(st.st_size)
        var bytes = [UInt8](repeating: 0, count: size)
        let readCount = bytes.withUnsafeMutableBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return -1 }
            var total = 0
            while total < size {
                let n = read(fd, base.advanced(by: total), size - total)
                if n > 0 {
                    total += n
                } else if n == 0 {
                    break
                } else if errno != EINTR {
                    return -1
                }
            }
            return total
        }
        guard readCount == size else { return nil }
        return String(bytes: bytes, encoding: .utf8)
    }
}

// MARK: - Maintenance in flight

/// Counts the passes that mix, recompress or prune retained audio
/// (`processSavedTranscript`, `processExistingRetainedAudio`). The "Don't
/// keep" sweep waits while one runs, so it never deletes a folder a
/// conversion is still writing into (the converted file would come back).
extension MeetingAudioStorageManager {
    private static let maintenanceCountLock = NSLock()
    nonisolated(unsafe) private static var maintenanceCount = 0 // guarded by maintenanceCountLock

    static var isRetainedAudioMaintenanceRunning: Bool {
        maintenanceCountLock.withLock { maintenanceCount > 0 }
    }

    static func beginRetainedAudioMaintenance() {
        maintenanceCountLock.withLock { maintenanceCount += 1 }
    }

    static func endRetainedAudioMaintenance() {
        maintenanceCountLock.withLock { maintenanceCount = max(0, maintenanceCount - 1) }
    }
}

// MARK: - Holding deletion

/// "Transcribe again" copies a meeting's tracks one at a time. No retention
/// deletion (early or the age window) may land between them, so the copy
/// holds deletion for as long as it runs, and each meeting's deletion runs
/// whole under the same lock: it either finishes before the copy starts or is
/// skipped until a later pass.
extension MeetingAudioStorageManager {
    private static let deletionHoldLock = NSLock()
    nonisolated(unsafe) private static var deletionHolds = 0 // guarded by deletionHoldLock

    private static let pauseLock = NSLock()
    nonisolated(unsafe) private static var pausedReasons: Set<String> = [] // guarded by pauseLock

    /// Runs one meeting's audio deletion unless something holds or pauses deletion.
    static func performingAudioDeletion(_ delete: () -> Bool) -> Bool {
        deletionHoldLock.lock()
        defer { deletionHoldLock.unlock() }
        guard deletionHolds == 0, pauseLock.withLock({ pausedReasons.isEmpty }) else { return false }
        return delete()
    }

    static var isAudioDeletionHeld: Bool {
        deletionHoldLock.withLock { deletionHolds > 0 } || pauseLock.withLock { !pausedReasons.isEmpty }
    }

    /// Pauses every retention deletion until the same `reason` is cleared,
    /// without waiting on a deletion already under way (safe on the main actor).
    static func setAudioDeletionPaused(_ paused: Bool, reason: String) {
        pauseLock.withLock {
            if paused { pausedReasons.insert(reason) } else { pausedReasons.remove(reason) }
        }
    }

    /// Holds retention deletion while `body` runs. The hold is taken off the
    /// main actor, since it waits for a deletion already under way.
    static func holdingAudioDeletion<T: Sendable>(_ body: () async throws -> T) async rethrows -> T {
        await Task.detached(priority: .userInitiated) {
            deletionHoldLock.withLock { deletionHolds += 1 }
        }.value
        defer { deletionHoldLock.withLock { deletionHolds = max(0, deletionHolds - 1) } }
        return try await body()
    }
}

// MARK: - Folder contents

extension MeetingAudioStorageManager {
    /// The app's own copy of an imported file keeps its source extension
    /// (`recording.mp3`, `recording.m4r`, ...), not only WAV or M4A. Retention
    /// treats any audio or video `recording` file as the meeting's audio too,
    /// and nothing else in the folder.
    static func isImportedRecordingPayload(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension),
              type.conforms(to: .audiovisualContent) else { return false }
        let stem = url.deletingPathExtension().lastPathComponent
        let rest = stem.dropFirst("recording".count)
        guard stem.hasPrefix("recording"),
              rest.isEmpty || (rest.first == "-" && rest.count >= 2 && rest.dropFirst().allSatisfy(\.isNumber)) else {
            return false
        }
        var status = stat()
        return lstat(url.path, &status) == 0 && (status.st_mode & S_IFMT) == S_IFREG
    }

    static func isDirectoryEmpty(_ directory: URL, fileManager: FileManager) -> Bool {
        guard isSafeNonSymlinkDirectory(directory, fileManager: fileManager) else { return false }
        guard let remaining = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ) else {
            return false
        }
        return remaining.isEmpty
    }
}
