import Foundation

func testMeetingFailureKind() {
    runSuite("MeetingFailureKind names what a failed-meeting retry ended as") {
        let mic = URL(fileURLWithPath: "/tmp/retry-outcome-mic.wav")
        func row(retryCount: Int, kind: PipelineErrorKind?, message: String) -> FailedTranscription {
            FailedTranscription(
                micAudioURL: mic,
                systemAudioURL: nil,
                errorMessage: message,
                retryCount: retryCount,
                errorKind: kind
            )
        }

        assertNil(
            MeetingFailureKind.retryOutcomeKind(
                published: true,
                retryCountBefore: 0,
                rowAfter: nil
            ),
            "a published retry has no failure outcome"
        )
        assertEqual(
            MeetingFailureKind.retryOutcomeKind(
                published: false,
                retryCountBefore: 0,
                rowAfter: row(retryCount: 1, kind: .noSpeechDetected, message: "Retry failed: No speech detected")
            ),
            "no_speech_detected",
            "a retry that ran reports the kind it re-failed with, not the original row's"
        )
        assertEqual(
            MeetingFailureKind.retryOutcomeKind(
                published: false,
                retryCountBefore: 2,
                rowAfter: row(retryCount: 2, kind: .pipelineFailed, message: "Recording stopped unexpectedly.")
            ),
            MeetingFailureKind.retryNotStartedOutcome,
            "a retry the pipeline turned away must not re-report the original failure"
        )
        assertEqual(
            MeetingFailureKind.retryOutcomeKind(
                published: false,
                retryCountBefore: 0,
                rowAfter: nil
            ),
            MeetingFailureKind.retryRowRemovedOutcome,
            "a row dropped during retry (audio gone) is its own outcome"
        )
    }

    runSuite("Cohere Nano and Cohere Transcribe 2B load and transcribe failures get their own failure kinds") {
        for model in [TranscriptionModelChoice.cohereNano, .cohereTranscribe2B] {
            assertEqual(
                MeetingFailureKind.classify(message: "\(model.title) model not loaded"),
                .modelNotLoaded,
                "\(model.title) not loaded is a model problem, not a generic pipeline failure"
            )
            assertEqual(
                MeetingFailureKind.classify(message: "\(model.title) failed to transcribe this audio."),
                .transcriptionInferenceFailed,
                "\(model.title) decode failure is an inference failure"
            )
            assertEqual(
                MeetingFailureKind.classify(errorKind: nil, message: "Retry failed: \(model.title) failed to transcribe this audio."),
                .transcriptionInferenceFailed,
                "the retry prefix doesn't hide the kind for \(model.title)"
            )
        }
    }

    runSuite("MeetingFailureKind classifies recording-too-short errors") {
        let kind = MeetingFailureKind.classify(
            message: "Invalid audio data provided. Must be at least 1 second of 16kHz audio."
        )

        assertEqual(kind, .recordingTooShort, "short captures should stay out of the generic bucket")
    }

    runSuite("MeetingFailureKind classifies import and retry short-audio copy") {
        assertEqual(
            MeetingFailureKind.classify(message: "That audio file is too short to transcribe. Choose audio that is at least two seconds long."),
            .recordingTooShort,
            "imported recordings that are too short should share the stable short-recording bucket"
        )
        assertEqual(
            MeetingFailureKind.classify(message: "That saved audio is too short to transcribe again."),
            .recordingTooShort,
            "saved-audio retry should preserve the same user-actionable short-recording bucket"
        )
    }

    runSuite("MeetingFailureKind does not overmatch generic minimum language") {
        let kind = MeetingFailureKind.classify(
            message: "Upload failed after at least one retry because the destination was unavailable."
        )

        assertEqual(kind, .unexpectedError, "minimum-language without audio context should not become recording_too_short")
    }

    runSuite("MeetingFailureKind keeps generic invalid audio separate from short recordings") {
        let kind = MeetingFailureKind.classify(
            message: "Invalid audio data: file header could not be decoded."
        )

        assertEqual(kind, .invalidAudioFormat, "generic invalid audio should not masquerade as a too-short recording")
    }

    runSuite("MeetingFailureKind classifies diarization failures") {
        let kind = MeetingFailureKind.classify(
            message: "PyAnnote inference failed: model weights missing"
        )

        assertEqual(kind, .diarizationFailed, "diarization-specific failures should be preserved for analytics")
    }

    runSuite("MeetingFailureKind classifies speaker finalization failures") {
        let kind = MeetingFailureKind.classify(
            message: "Failed to finalize speaker names"
        )

        assertEqual(kind, .speakerFinalizationFailed, "post-save speaker naming errors should stay out of transcript-failed telemetry")
    }

    runSuite("MeetingFailureKind classifies broader microphone-access wording") {
        let kind = MeetingFailureKind.classify(
            message: "Turn on Microphone access in System Settings before recording a meeting."
        )

        assertEqual(kind, .microphonePermission, "microphone access wording should stay centralized in the canonical classifier")
    }

    runSuite("MeetingFailureKind keeps inconclusive access checks out of the denial bucket") {
        let kind = MeetingFailureKind.classify(
            message: "System audio didn't start after macOS returned an inconclusive access check."
        )

        assertEqual(
            kind,
            .systemAudioPermissionCheckInconclusive,
            "a transport failure must not be presented as a permission denial"
        )
    }

    runSuite("MeetingFailureKind classifies capture-start failures by observed source") {
        assertEqual(
            MeetingFailureKind.classify(message: "Microphone didn't start. Check your input device."),
            .microphoneStartFailed,
            "mic readiness failures should stay start-specific"
        )
        assertEqual(
            MeetingFailureKind.classify(message: "System audio couldn't start. Try recording again."),
            .systemAudioStartFailed,
            "system stream failures should stay start-specific"
        )
        assertEqual(
            MeetingFailureKind.classify(message: "Meeting audio didn't start. Check your audio devices."),
            .meetingAudioStartFailed,
            "unknown/both-source failures should stay start-specific"
        )
    }

    runSuite("MeetingFailureKind classifies the mic watchdog give-up as device loss, not a start failure") {
        assertEqual(
            MeetingFailureKind.classify(
                message: "Audio device unavailable — recording stopped after 5 recovery attempts. Reconnect your microphone and try again."
            ),
            .audioDeviceUnavailable,
            "a mid-meeting device loss contains 'unavailable' and 'microphone' but is not a start failure"
        )
        assertEqual(
            MeetingFailureKind.classify(message: "Microphone recovery failed after the device changed."),
            .audioDeviceUnavailable,
            "recovery-failure wording should keep its own bucket"
        )
    }

    runSuite("MeetingFailureKind classifies no-speech results") {
        let kind = MeetingFailureKind.classify(
            message: "No speech detected in the audio."
        )

        assertEqual(kind, .noSpeechDetected, "audio with no spoken content should get a direct user-facing bucket")
    }

    runSuite("MeetingFailureKind classifies unusable microphone artifacts") {
        let kind = MeetingFailureKind.classify(
            message: "Microphone audio was not usable"
        )

        assertEqual(kind, .microphoneAudioUnusable, "mic artifact failures should stay source-specific")
    }

    runSuite("MeetingFailureKind marks expected empty transcript outcomes as skipped") {
        assertTrue(
            MeetingFailureKind.recordingTooShort.shouldReportAsSkippedTranscript,
            "short recordings should be reported as expected skips"
        )
        assertTrue(
            MeetingFailureKind.emptyAudio.shouldReportAsSkippedTranscript,
            "empty audio should be reported as an expected skip"
        )
        assertTrue(
            MeetingFailureKind.noSpeechDetected.shouldReportAsSkippedTranscript,
            "audio with no speech should be reported as an expected skip"
        )
        assertFalse(
            MeetingFailureKind.transcriptionInferenceFailed.shouldReportAsSkippedTranscript,
            "model failures should still report as transcript failures"
        )
        assertFalse(
            MeetingFailureKind.pipelineFailed.shouldReportAsSkippedTranscript,
            "pipeline failures should still report as transcript failures"
        )
    }

    runSuite("MeetingFailureKind classifies save failures") {
        let kind = MeetingFailureKind.classify(
            message: "Failed to save transcript: Could not write transcript to meetings"
        )

        assertEqual(kind, .saveFailed, "save failures should keep their own analytics bucket")
    }

    runSuite("MeetingFailureKind classifies speaker-name finalization failures") {
        let kind = MeetingFailureKind.classify(
            message: "Speaker names could not be saved. The transcript saved, but speaker-name finalization failed."
        )

        assertEqual(kind, .speakerNameFinalizationFailed, "speaker-name save failures should stay out of generic transcript save failures")
    }

    runSuite("MeetingFailureKind classifies support-thread speaker-name save wording") {
        let kind = MeetingFailureKind.classify(
            message: "Couldnt save speaker names. Saved them all in preview window, then got failed to save need another pass."
        )

        assertEqual(kind, .speakerNameFinalizationFailed, "Save-stage speaker-name failures should not become generic transcript save failures")
    }

    runSuite("MeetingFailureKind classifies pipeline-busy errors") {
        let kind = MeetingFailureKind.classify(
            message: "Transcription already in progress"
        )

        assertEqual(kind, .pipelineBusy, "pipeline-busy rejections from TranscriptionTaskManager should not fall to unexpected_error")
    }

    runSuite("MeetingFailureKind classifies retry pipeline failures") {
        let kind = MeetingFailureKind.classify(
            message: "Retry failed"
        )

        assertEqual(kind, .pipelineFailed, "retry orchestration failures should stay out of unexpected_error")
    }

    runSuite("MeetingFailureKind preserves retry root causes") {
        let kind = MeetingFailureKind.classify(
            message: "Retry failed: Parakeet inference failed"
        )

        assertEqual(kind, .transcriptionInferenceFailed, "retry wrappers should not hide the concrete model failure")
    }

    runSuite("MeetingFailureKind keeps the saved-language Whisper guidance out of the inference bucket") {
        let messages = [
            "This recording has a saved language choice. Select a Whisper model in Settings to transcribe it in that language.",
            "Retry failed: Select a Whisper model in Settings to transcribe this recording in its saved language.",
            "Apple Speech can't transcribe Finnish. Select a Whisper model in Settings to transcribe this recording in that language.",
        ]
        for message in messages {
            assertEqual(
                MeetingFailureKind.classify(message: message),
                .languageNeedsWhisperModel,
                "a Parakeet retry of a saved language needs the settings fix, not model-failure copy"
            )
            let copy = MeetingFailureCopy.make(forMessage: message, shortErrorMessage: message, isRetryable: true)
            assertEqual(copy.title, "Choose a compatible model", "Home and the overlay should name the fix")
            assertTrue(copy.detail.contains("Voice model in Settings › Advanced"), "the copy should say where the model picker is")
        }
    }

    runSuite("MeetingFailureKind classifies model-not-ready wording") {
        let kind = MeetingFailureKind.classify(
            message: "Meeting transcription models were not ready. Try again after models finish loading."
        )

        assertEqual(kind, .modelNotLoaded, "model warmup failures should not fall to unexpected_error")
    }

    runSuite("MeetingFailureKind classifies generic pipeline failures") {
        let kind = MeetingFailureKind.classify(
            message: "Pipeline failed"
        )

        assertEqual(kind, .pipelineFailed, "generic pipeline failures should have a stable bucket")
    }

    runSuite("MeetingFailureKind classifies model runtime wording") {
        let kind = MeetingFailureKind.classify(
            message: "ASR preprocessor failed while running CoreML prediction"
        )

        assertEqual(kind, .transcriptionInferenceFailed, "model runtime failures should land in the inference bucket")
    }

    runSuite("MeetingFailureKind classifies stop-timeout errors") {
        let kind = MeetingFailureKind.classify(
            message: "Recording stop timed out before audio files were finalized."
        )

        assertEqual(kind, .stopTimeout, "stop-timeout failures should keep their own bucket so retry copy can target them")
    }

    runSuite("MeetingFailureKind classifies saved-before-quit recovery") {
        let kind = MeetingFailureKind.classify(
            message: "Meeting saved before quit. Audio is safe; finish the transcript from Home after reopening."
        )

        assertEqual(kind, .savedBeforeQuit, "intentional quit recovery should not look like a broken meeting")
    }

    runSuite("MeetingFailureKind classifies imported-audio preparation failures") {
        assertEqual(
            MeetingFailureKind.classify(message: "The selected audio file could not be found. It may have been moved or deleted."),
            .importFileMissing,
            "missing import files should not fall into unexpected_error"
        )
        assertEqual(
            MeetingFailureKind.classify(message: "That file does not look like audio. Choose a WAV, MP3, M4A, AAC, or AIFF file."),
            .importUnsupportedFile,
            "unsupported import files should have a stable bucket"
        )
        assertEqual(
            MeetingFailureKind.classify(message: "That file does not include a readable audio track. Choose a WAV, MP3, M4A, AAC, AIFF, MP4, or MOV file."),
            .importUnsupportedFile,
            "movie imports without audio should have the same unsupported-file bucket"
        )
        assertEqual(
            MeetingFailureKind.classify(message: "Transcripted couldn't copy that audio file into its working area. Check disk space and try again."),
            .importCopyFailed,
            "copy failures should point to the working-area step"
        )
        assertEqual(
            MeetingFailureKind.classify(message: "Transcripted couldn't copy or extract that recording into its working area. Check disk space and try again."),
            .importCopyFailed,
            "video extraction failures should point to the same working-area step"
        )
    }

    runSuite("MeetingFailureCopy surfaces imported-audio repair guidance") {
        let copy = MeetingFailureCopy.make(
            forMessage: "That file does not look like audio. Choose a WAV, MP3, M4A, AAC, or AIFF file.",
            shortErrorMessage: "Unsupported audio file.",
            isRetryable: false
        )

        assertEqual(copy.title, "Choose a recording with audio", "unsupported import files should get direct user guidance")
    }

    runSuite("MeetingFailureCopy surfaces stop-timeout retry guidance") {
        let copy = MeetingFailureCopy.make(
            forMessage: "Recording stop timed out before audio files were finalized.",
            shortErrorMessage: "Recording stop timed out.",
            isRetryable: true
        )

        assertEqual(copy.title, "Recording may be cut off", "stop-timeout users should see specific copy, not generic retry phrasing")
    }

    runSuite("MeetingFailureCopy surfaces saved-before-quit recovery guidance") {
        let copy = MeetingFailureCopy.make(
            forMessage: "Meeting saved before quit. Audio is safe; finish the transcript from Home after reopening.",
            shortErrorMessage: "Meeting saved before quit.",
            isRetryable: true
        )

        assertEqual(copy.title, "Saved when you quit", "quit recovery should not look like a failure")
        assertTrue(copy.detail.contains("The audio is safe"), "quit recovery should reassure users that audio was kept")
    }

    runSuite("MeetingFailureKind falls back to an explicit unexpected bucket") {
        let kind = MeetingFailureKind.classify(
            message: "Something odd happened while processing the meeting"
        )

        assertEqual(kind, .unexpectedError, "unknown failures should avoid the vague 'other' label")
    }

    runSuite("MeetingFailureKind prefers a typed errorKind over message text") {
        // The message alone would legacy-match .recordingTooShort — the typed
        // kind must win so a stale/generic message can't override it.
        let kind = MeetingFailureKind.classify(errorKind: .saveFailed, message: "Recording too short")

        assertEqual(kind, .saveFailed, "a typed errorKind should override legacy message matching")
    }

    runSuite("MeetingFailureKind falls back to message matching when errorKind is nil") {
        let kind = MeetingFailureKind.classify(errorKind: nil, message: "Recording too short")

        assertEqual(kind, .recordingTooShort, "nil errorKind should defer to the legacy string classifier")
    }

    runSuite("MeetingFailureKind maps PipelineErrorKind naming differences correctly") {
        // These two rename across the Core/Meeting boundary — pin the mapping
        // explicitly so a future rename on either side is caught here.
        assertEqual(
            MeetingFailureKind(errorKind: .transcriptionAlreadyInProgress),
            .pipelineBusy,
            "PipelineErrorKind.transcriptionAlreadyInProgress should map to MeetingFailureKind.pipelineBusy"
        )
        assertEqual(
            MeetingFailureKind(errorKind: .missingSystemAudio),
            .systemAudioPermission,
            "PipelineErrorKind.missingSystemAudio should map to MeetingFailureKind.systemAudioPermission"
        )
    }

    // MARK: - Codex review regression: text-routed errors keep classifying
    // exactly as they did on main once TranscriptionTaskManager.failureKind(for:)
    // stopped persisting a kind for non-typed errors. classify(errorKind: nil,
    // message:) always defers to classify(message:), so these pin the same
    // three example messages the Core-side regression tests use to their
    // (unchanged) legacy bucket.

    runSuite("MeetingFailureKind classifies the CoreAudio -50 regression message as unexpected") {
        let message = "The operation couldn't be completed. (com.apple.coreaudio.avfaudio error -50.)"

        assertEqual(
            MeetingFailureKind.classify(errorKind: nil, message: message),
            .unexpectedError,
            "a raw CoreAudio device error with no typed kind should stay in the generic bucket, not a specific one it never earned"
        )
    }

    runSuite("MeetingFailureKind classifies the broad empty-audio regression message") {
        let message = "Empty audio was captured from the input device"

        assertEqual(
            MeetingFailureKind.classify(errorKind: nil, message: message),
            .emptyAudio,
            "classify(message:) is unchanged by the errorKind fix — this message already matched its own 'empty audio' keyword on main"
        )
    }

    runSuite("MeetingFailureKind classifies the screen-recording regression message") {
        let message = "Recording stopped because Screen Recording access was revoked mid-capture"

        assertEqual(
            MeetingFailureKind.classify(errorKind: nil, message: message),
            .systemAudioPermission,
            "classify(message:) is unchanged by the errorKind fix — this message already matched its own 'screen recording' keyword on main"
        )
    }
}
