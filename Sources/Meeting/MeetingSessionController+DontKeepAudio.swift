import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

/// Meeting audio set to "Don't keep" (Settings › Storage): the session tells
/// `MeetingDontKeepAudioSweeper` when it is safe to decide and what the people
/// database says about a meeting's waiting voices.
extension MeetingSessionController {
    /// Called once by the app at launch. Tests and harnesses that build a
    /// session never install it, so they never sweep a capture library.
    func installDontKeepAudioSweeper() {
        MeetingDontKeepAudioSweeper.shared.install(
            contextProvider: { [weak self] in self?.dontKeepAudioContext() },
            sweep: { context in
                await Task.detached(priority: .utility) {
                    // Fails closed: an offline custom library never sends the
                    // sweep to the default library instead.
                    guard let meetings = MeetingStoragePaths.speakerReviewTranscriptsFolder else { return 0 }
                    return MeetingAudioStorageManager.pruneRetainedAudio(
                        in: meetings,
                        stopOnCancellation: true,
                        dontKeep: context
                    )
                }.value
            }
        )
        // Saved people moving to a new voice model hold early deletion back;
        // check again once they've moved.
        // The move may read retained audio for named people, so no retention
        // deletion runs while it does (the age window included).
        // `@Published` delivers before the property changes, so the emitted
        // phase is the truth here, never a reread of the gate.
        voiceprintMigrationGate.$phase
            .sink { phase in
                // Paused only while moving; a finished or failed move lets it run again.
                var isMoving = false
                if case .moving = phase { isMoving = true }
                MeetingAudioStorageManager.setAudioDeletionPaused(isMoving, reason: "voiceprint_migration")
                MeetingDontKeepAudioSweeper.shared.requestSweep()
            }
            .store(in: &cancellables)
        // A review opening or work starting invalidates any decision already
        // made in a sweep under way.
        taskManager.$speakerNamingRequest
            .combineLatest(taskManager.$activeCount)
            .sink { _ in SpeakerAnswersGeneration.bump() }
            .store(in: &cancellables)
    }

    /// Nil while anything could still need a saved meeting's audio, or the
    /// answer about its speakers can't be trusted:
    /// - saved people are still moving to a new voice model (their ids may
    ///   not resolve yet);
    /// - a speaker review is on screen or queued;
    /// - a meeting is queued, preparing or transcribing, including "Transcribe
    ///   again" while it copies the saved audio it will read.
    func dontKeepAudioContext() -> MeetingDontKeepAudioContext? {
        guard voiceprintMigrationGate.isOpen,
              // Any review on screen or queued, even one that only lists who was
              // recognized: a correction there may still want the audio.
              taskManager.speakerNamingRequest == nil,
              !taskManager.hasSpeakerReviewAwaitingAnswers,
              !hasBackgroundTranscriptionWork,
              savedAudioPreparation == nil else { return nil }
        let database = speakerDatabase
        return MeetingDontKeepAudioContext(
            waitingSavedVoices: { ids in
                guard database.isReadable else { return nil }
                return MeetingDontKeepAudioPolicy.waitingSavedVoices(among: ids) { id in
                    Self.dontKeepSavedVoice(id, in: database)
                }
            },
            skippedCallKeys: SpeakerReviewSkippedCalls.load()
        )
    }

    nonisolated private static func dontKeepSavedVoice(
        _ id: UUID, in database: SpeakerDatabase
    ) -> MeetingDontKeepAudioPolicy.SavedVoice {
        let read: MeetingDontKeepAudioPolicy.SavedVoiceRead
        if database.getSpeaker(id: id) != nil {
            read = .found
        } else if let survivorID = database.mergeSurvivorId(of: id) {
            read = database.getSpeaker(id: survivorID).map { .mergedInto(survivorName: $0.displayName) } ?? .survivorUnreadable
        } else {
            read = .noRecord
        }
        return MeetingDontKeepAudioPolicy.savedVoice(from: read)
    }
}
