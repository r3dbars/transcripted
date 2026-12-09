// DictationSessionController+Recovery.swift
// Saved-audio cleanup, Quit admission, Retry Saving, and recording interruptions.

import AppKit

extension DictationSessionController {
    /// Launch: delete short dictation audio left from an earlier run. A saved
    /// recording is only offered while its own take's message is up, so a
    /// short leftover is private audio nobody will ask for. One of 30 s or
    /// more stays on disk with no prompt. Runs off the main actor; files
    /// written after this call (this run's takes) are kept.
    /// Skipped for a second copy run with the single-instance guard off: the
    /// first copy may be offering one of these files right now.
    func purgeLeftoverStoppedAudio() {
        let logger = appState?.logger
        guard !SingleInstanceGuard.isDisabledByEnvironment else {
            logger?.log("DICTATION | leftover saved recordings kept: single-instance guard is off")
            return
        }
        let cutoff = Date()
        let purge = Task.detached(priority: .utility) {
            DictationStoppedAudioRecoveryStore.purgeLeftovers(createdBefore: cutoff)
        }
        Task { @MainActor in
            let removed = await purge.value
            guard removed > 0 else { return }
            logger?.log("DICTATION | removed \(removed) short saved recording(s) left from an earlier run")
        }
    }

    /// The button on a message about a long take's saved recording. The
    /// messages used to point at Capture → Transcribe Audio File, a menu that
    /// only shows while Transcripted is frontmost. Transcribe It runs that
    /// same import on the saved file, and the meeting importer cleans the
    /// recording up once its transcript is saved.
    func savedDictationAudioAction(for url: URL) -> (title: String, action: () -> Void) {
        guard let onTranscribeSavedAudio else {
            return ("Show in Finder", { [weak self] in
                self?.overlayController?.hideWithConfirmAnimation()
                NSWorkspace.shared.activateFileViewerSelecting([url])
            })
        }
        return (DictationSavedAudioActionCopy.transcribeTitle, { [weak self] in
            self?.overlayController?.hideWithConfirmAnimation()
            onTranscribeSavedAudio(url)
        })
    }

    // finishDictationForTermination (Quit) lives in
    // DictationSessionPipeline.swift, where tests run it on a fake controller.

    var currentStoppedAudioRecoveryWAVExists: Bool {
        guard let stoppedAudioRecovery,
              stoppedAudioRecovery.sessionID == currentDictationSessionID else { return false }
        return FileManager.default.fileExists(atPath: stoppedAudioRecovery.url.path)
    }

    func showFailedCheckpointRecoveryError() {
        guard let overlayController else { return }
        let notice = DictationTerminationAdmissionPolicy.retainedAudioNotice(
            isDictating: isDictating,
            hasRecoverableRecording: appState?.sttRouter.hasRecoverableRecording == true,
            hasCheckpointSignal: stoppedAudioCheckpointSignal != nil,
            recoveryWAVExists: currentStoppedAudioRecoveryWAVExists,
            interruptionKeptThisSessionsAudio: interruptedRetainedAudio?.sessionID == currentDictationSessionID
        )
        switch notice {
        case .retrySaving:
            overlayController.showError(
                "Audio is only in memory. Keep Transcripted open; check storage, then Retry saving.",
                actionTitle: "Retry saving",
                action: { [weak self] in self?.retrySavingRetainedDictationAudio() }
            )
        case .interruptedAudio:
            // The interruption's notice was dismissed or replaced; its audio
            // is still in memory, so offer the same way out again.
            guard let interrupted = interruptedRetainedAudio else { return }
            showInterruptionNotice(interrupted)
        case .contactSupport:
            overlayController.showError(
                "Audio couldn't be saved safely. Keep Transcripted open and contact support."
            )
        }
    }

    private func retrySavingRetainedDictationAudio() {
        let sessionID = currentDictationSessionID
        guard let checkpointSignal = stoppedAudioCheckpointSignal else {
            overlayController?.closeIfOnClearedMessage()
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await DictationRetainedAudioRetry.run(
                DictationRetainedAudioRetry.Steps(
                    waitForCheckpoint: {
                        await checkpointSignal.waitForCompletion(timeoutNanoseconds: 2_000_000_000)
                    },
                    onCheckpointTimeout: {
                        if self.currentDictationSessionID == sessionID && !self.isDictating {
                            self.showFailedCheckpointRecoveryError()
                        }
                    },
                    canRetry: {
                        guard let (appState, _) = self.readyState() else { return false }
                        return DictationTerminationAdmissionPolicy.canRetrySaving(
                            isDictating: self.isDictating,
                            checkpointSettled: true,
                            hasRecoverableRecording: appState.sttRouter.hasRecoverableRecording,
                            recoveryWAVExists: self.currentStoppedAudioRecoveryWAVExists,
                            isCurrentSession: self.currentDictationSessionID == sessionID,
                            hasPendingStart: self.startupTask != nil || self.recordingStartRetryTask != nil
                        )
                    },
                    // The previous stop has released its model lease and
                    // completed its checkpoint signal. Readmit this same
                    // retained recording only.
                    resetStopGate: { self.stopFinalizationGate.reset() },
                    readmit: {
                        // Not a microphone start: the App Nap label already
                        // says "stop finalization" (see `processActivityLabel`).
                        // The listening state is an admission input, not a new mic start.
                        self.isDictating = true
                        self.overlayController?.state = .listening
                        self.overlayController?.markRetainedRecordingForEscape()
                    },
                    stopWithoutPaste: { self.stopDictationAndPaste(trigger: .unknown, autoPaste: false) },
                    afterStop: {
                        guard let overlayController = self.overlayController,
                              self.isDictating,
                              self.stopFinalizationGate.admittedSessionID == sessionID else { return }
                        // The listening state above is only the stop-policy admission
                        // input. Present Saving immediately, including in mini mode.
                        overlayController.state = .drafting
                        overlayController.showLoadingState(
                            near: self.sessionSourceApp,
                            presentation: .init(
                                title: "Saving audio",
                                detail: "Retrying the recording already captured.",
                                progress: 0.2,
                                status: "Saving"
                            )
                        )
                    }
                )
            )
            // Nothing left to retry, and no newer take owns the island: close
            // the "Writing" the cleared Retry message fell back to.
            if outcome == .notRetried, self.currentDictationSessionID == sessionID, !self.isDictating {
                self.overlayController?.closeIfOnClearedMessage()
            }
        }
    }

    func handleDictationInterruption() {
        let plan = DictationInterruptionPlan.make(
            hasRecoverableRecording: appState?.sttRouter.hasRecoverableRecording ?? false
        )
        let interruptedSessionID = currentDictationSessionID
        let interruptedCheckpointSignal = stoppedAudioCheckpointSignal
        cancelActiveTasks(cancelRecording: plan.cancelRecording)
        isDictating = false
        appState?.runtimeDiagnostics.clearSession(kind: "dictation", outcome: "interrupted")
        appState?.logger.log("DICTATION | interrupted")
        DiagnosticsTrail.record(
            logger: appState?.logger,
            level: .warning,
            engine: "dictation",
            event: "dictation_recording_interrupted",
            message: "Dictation recording was interrupted",
            context: dictationContext(
                extra: [
                    "trigger": currentDictationTrigger.rawValue,
                    "duration_ms": "\(Int((CFAbsoluteTimeGetCurrent() - sessionStartTime) * 1000))"
                ]
            )
        )
        let interrupted = DictationInterruptedRetainedAudio(
            sessionID: interruptedSessionID,
            plan: plan,
            checkpointSignal: interruptedCheckpointSignal
        )
        interruptedRetainedAudio = plan.cancelRecording ? nil : interrupted
        showInterruptionNotice(interrupted)
    }

    /// The interruption's message and its action. Shown again, unchanged,
    /// when a press or Quit is refused for the audio it kept.
    func showInterruptionNotice(_ interrupted: DictationInterruptedRetainedAudio) {
        let plan = interrupted.plan
        let interruptedSessionID = interrupted.sessionID
        let interruptedCheckpointSignal = interrupted.checkpointSignal
        overlayController?.showError(
            plan.message,
            actionTitle: plan.actionTitle,
            action: { [weak self] in
                guard let self else { return }
                switch plan.action {
                case .transcribeCapturedAudio(let autoPaste):
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        // An interrupted stop may still be awaiting a detached
                        // WAV write/cleanup. Readmit only after its owner exits,
                        // so an explicit retry cannot share that file mid-write.
                        _ = await DictationInterruptedAudioReadmission.run(DictationInterruptedAudioReadmission.Steps(
                            waitForInterruptedCheckpoint: { await interruptedCheckpointSignal?.wait() },
                            stillOwnsRecording: {
                                self.currentDictationSessionID == interruptedSessionID && !self.isDictating
                            },
                            hasRecoverableRecording: { self.appState?.sttRouter.hasRecoverableRecording == true },
                            audioGone: {
                                self.overlayController?.showError(
                                    "The captured audio is no longer available. Start a new dictation.",
                                    actionTitle: "Try again",
                                    action: { [weak self] in
                                        guard let self else { return }
                                        self.retryDictation(
                                            sourceApp: self.sessionSourceApp
                                        )
                                    }
                                )
                            },
                            resetStopFence: { self.stopFinalizationGate.reset() },
                            readmit: {
                                // Not a microphone start: the App Nap label
                                // already says "stop finalization".
                                // The listening state is an admission input, not a new mic start.
                                self.isDictating = true
                                self.overlayController?.state = .listening
                                self.overlayController?.markRetainedRecordingForEscape()
                            },
                            stop: { self.stopDictationAndPaste(trigger: .unknown, autoPaste: autoPaste) },
                            afterStop: {
                                // Same as Retry saving: the mic is closed, so
                                // don't show Listening while the kept audio is
                                // saved and transcribed.
                                guard let overlayController = self.overlayController,
                                      self.isDictating,
                                      overlayController.state == .listening,
                                      self.stopFinalizationGate.admittedSessionID == interruptedSessionID else { return }
                                overlayController.state = .drafting
                            }
                        ))
                    }
                case .retryDictation:
                    self.retryDictation(sourceApp: self.sessionSourceApp)
                }
            }
        )
    }
}

/// An interruption that kept its take's audio in memory: whose it was, and
/// the notice it showed.
struct DictationInterruptedRetainedAudio {
    let sessionID: UUID
    let plan: DictationInterruptionPlan
    let checkpointSignal: DictationStoppedAudioCheckpointSignal?
}
