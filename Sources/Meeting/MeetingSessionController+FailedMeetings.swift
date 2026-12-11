// MeetingSessionController+FailedMeetings.swift
// Unexpected-stop archiving and the FailedMeetingStore factory.

import AppKit
import Combine
import Foundation
import TranscriptedCore

@MainActor
extension MeetingSessionController {
    /// The capture is already closed; archiving must not hold its start gate or
    /// overwrite state if another meeting action runs while the disk is busy.
    func archiveUnexpectedStoppedRecording(
        files: (micURL: URL?, systemURL: URL?),
        failureMessage: String,
        snapshot: RecordingStopSnapshot
    ) async -> Bool {
        let archiveActionIdentity = meetingActionIdentity
        return await MeetingStopSequence.archiveUnexpectedStop(
            releaseCapture: {
                transition(to: .error("Recording stopped early. Saving audio for retry."), reason: "unexpected_capture_stop")
                Self.runtimeDiagnosticsRecorder?.clearSession(kind: "meeting", outcome: "capture_stopped_under_controller")
            },
            archive: {
                await failedMeetingStore.preserveFailedMeetingForRetryAfterArchive(
                    micAudioURL: files.micURL,
                    systemAudioURL: files.systemURL,
                    errorMessage: failureMessage,
                    meetingTitle: snapshot.suggestedTitle,
                    sourceApp: snapshot.sourceApp,
                    recordingDate: snapshot.recordingStartedAt,
                    splitLocalSpeakers: LocalSpeakerPreferences.isEnabled(),
                    languageSelection: snapshot.languageSelection,
                    micOnlyByChoice: snapshot.skippedSystemAudioTap
                )
            },
            stillOwnsCompletion: { meetingActionIdentity == archiveActionIdentity },
            finish: { preserved in
                transition(
                    to: .error(MeetingFailureCopy.unexpectedStopMessage(
                        preserved: preserved,
                        failureKind: MeetingFailureKind.classify(message: failureMessage)
                    )),
                    reason: "unexpected_capture_stop"
                )
            }
        )
    }

    private func prepareStoppedAudioRecoveryForRetry(failedMeetingID: UUID) {
        activeStoppedAudioRecovery = stoppedAudioRecoveryRetryRegistry.recovery(
            for: failedMeetingID
        )
    }

    private func discardStoppedAudioRecoveryForRetry(failedMeetingID: UUID) {
        let recovery = stoppedAudioRecoveryRetryRegistry.remove(for: failedMeetingID)
        if activeQueuedTranscriptionJobID == failedMeetingID {
            activeStoppedAudioRecovery = nil
        }
        guard recovery != nil else { return }
        Task.detached(priority: .utility) {
            DictationStoppedAudioRecoveryStore.cleanup(recovery, explicitDiscard: true)
        }
    }

    func makeFailedMeetingStore() -> FailedMeetingStore {
        FailedMeetingStore(
            taskManager: taskManager,
            failedManager: failedManager,
            canRetry: { [weak self] in
                guard let self else { return false }
                // isRecording is steady-state-only (state == .recording) —
                // isCaptureSessionActive also covers .startingRecording/
                // .stoppingRecording, so a retry (which awaits
                // prepareModelsForRetry -> prepareModels()) can't launch
                // during those windows and race a live capture the way
                // FailedMeetingStore.prepareModelsForRetry's unconditional
                // prepareModels() call already had to be guarded against
                // internally (see prepareModels()'s .loadingModels guard).
                return !self.isCaptureSessionActive
                    && !self.hasBackgroundTranscriptionWork
                    && !self.isSpeakerReviewPending
            },
            prepareModelsForRetry: { [weak self] in
                guard let self else { return false }
                self.meetingActionIdentity = UUID()
                // Hold while saved people move to the new voiceprint model. If
                // a meeting started transcribing meanwhile, it goes first and
                // the row stays retryable.
                if await self.voiceprintMigrationGate.waitUntilOpen(),
                   self.isCaptureSessionActive || self.hasBackgroundTranscriptionWork || self.isSpeakerReviewPending {
                    return false
                }
                await self.prepareModels()
                guard case .ready = self.state else { return false }
                return true
            },
            markRetryStarted: { [weak self] in
                self?.activeTranscriptionTrigger = .unknown
            },
            prepareStoppedAudioRecoveryForRetry: { [weak self] failedMeetingID in
                self?.prepareStoppedAudioRecoveryForRetry(failedMeetingID: failedMeetingID)
            },
            discardStoppedAudioRecoveryForRetry: { [weak self] failedMeetingID in
                self?.discardStoppedAudioRecoveryForRetry(failedMeetingID: failedMeetingID)
            },
            publishRefresh: { [weak self] in
                self?.refreshFailedMeetings()
            },
            diagnosticsContext: { [weak self] extra in
                self?.baseDiagnosticsContext(extra: extra) ?? extra
            }
        )
    }
}
