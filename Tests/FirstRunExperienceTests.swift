import Foundation

func testFirstRunExperience() {
    runSuite("The voice model moves up top only when it failed or is downloading") {
        func needs(_ state: ParakeetModelState, installed: Bool = true,
                   model: TranscriptionModelChoice = .parakeetTDTv3) -> Bool {
            FirstRunExperience.modelNeedsAttention(
                state, card: FirstRunExperience.modelCard(for: state, model: model, isLocallyInstalled: installed)
            )
        }
        assertTrue(needs(.failed("Model load failed")), "a failed model needs the person")
        assertTrue(needs(.downloading(progress: 0.4)), "a download in progress shows up top")
        assertFalse(needs(.notLoaded), "idle (On demand) is normal and stays in Advanced")
        assertFalse(needs(.cached), "downloaded and waiting is normal")
        assertFalse(needs(.loading), "loading is normal, so the card doesn't jump")
        assertFalse(needs(.ready))
    }

    runSuite("Parakeet v3 persistence copy uses the approximate required CoreML download size") {
        let detail = FirstRunExperience.modelPersistenceDetail(for: .parakeetTDTv3)
        assertTrue(detail.hasPrefix("One-time ~600 MB download."))
        assertEqual(TranscriptionModelChoice.parakeetTDTv3.approximateDownloadSize, "~600 MB")
        assertTrue(detail.contains("saved on this Mac"))
    }

    runSuite("FirstRunExperience.onboardingPermissions — meetings-first setup does not hard-block on System Audio") {
        assertTrue(
            FirstRunExperience.hasRequiredMeetingSetup(microphoneGranted: true),
            "meetings-first onboarding should let users continue after Microphone so System Audio can be explained in context"
        )
        assertFalse(
            FirstRunExperience.hasRequiredMeetingSetup(microphoneGranted: false),
            "meetings-first onboarding still needs Microphone before call detection or recording can work"
        )
    }

    runSuite("FirstRunExperience.onboardingCompletionAnalyticsProperties — keeps completion payload coarse") {
        let properties = FirstRunExperience.onboardingCompletionAnalyticsProperties(
            completionPath: .meetings,
            microphoneGranted: false,
            microphoneSkipped: true,
            systemAudioGranted: true,
            calendarGranted: false,
            meetingPromptsEnabled: true,
            firstDictationSaved: true,
            anonymousUsageEnabled: true,
            crashReportingEnabled: false,
            elapsedSeconds: 75
        )

        assertEqual(properties["microphone_skipped"], "true", "setup completion may include microphone skip")
        assertEqual(properties["dictation_ready"], "false", "completing setup is not proof of dictation readiness")
        assertEqual(properties["completion_flow"], "meetings", "completion flow should stay a coarse enum")
        assertEqual(properties["meeting_recording_ready"], "true", "completion should preserve meeting readiness")
        assertEqual(properties["calendar_status"], "not_granted", "calendar status should avoid raw event details")
        assertEqual(properties["anonymous_usage_enabled"], "true", "completion should preserve analytics preference state")
        assertEqual(properties["crash_reporting_enabled"], "false", "completion should preserve crash preference state")
        assertEqual(properties["first_dictation_saved"], "true", "completion should preserve whether the first dictation save happened")
        assertEqual(properties["flow_elapsed_bucket"], "30_119s", "completion should bucket elapsed time")
        assertEqual(properties["step_id"], "done", "completion should anchor to the final onboarding step")
        assertNil(properties["transcript"], "completion analytics should not include spoken content")
        assertNil(properties["audio_path"], "completion analytics should not include local paths")
        assertNil(properties["meeting_title"], "completion analytics should not include titles")

        let sanitized = AnalyticsPayloadSanitizer.sanitizeProperties(
            properties,
            allowedKeys: AnalyticsEventPolicy.policy(forEvent: "onboarding_completed")?.allowedProperties ?? []
        )
        assertEqual(sanitized["completion_flow"], "meetings", "completion flow should survive analytics sanitization")
    }

    runSuite("FirstRunExperience.onboardingCompletionAnalyticsProperties — handles dictation-only completion without elapsed timing") {
        let properties = FirstRunExperience.onboardingCompletionAnalyticsProperties(
            completionPath: .dictation,
            systemAudioGranted: false,
            calendarGranted: true,
            meetingPromptsEnabled: false,
            firstDictationSaved: false,
            anonymousUsageEnabled: false,
            crashReportingEnabled: true,
            elapsedSeconds: nil
        )

        assertEqual(properties["completion_flow"], "dictation", "dictation-only completion should stay distinct")
        assertEqual(properties["meeting_recording_ready"], "false", "missing system audio should be preserved")
        assertEqual(properties["first_dictation_saved"], "false", "completion should not invent a first dictation save")
        assertEqual(properties["calendar_status"], "disabled", "disabled meeting prompts should not report calendar as granted")
        assertNil(properties["flow_elapsed_bucket"], "missing elapsed time should not invent a duration bucket")
    }

    runSuite("FirstRunExperience.meetingAction — switches menu copy while recording") {
        let idle = FirstRunExperience.meetingAction(
            dictationReady: true,
            meetingsStatus: "Ready",
            isRecording: false
        )
        let recording = FirstRunExperience.meetingAction(
            dictationReady: true,
            meetingsStatus: "Ready",
            isRecording: true
        )

        assertEqual(idle.title, "Record Meeting", "idle menu action should invite recording a meeting")
        assertEqual(idle.symbolName, "record.circle.fill", "idle menu action should use the record icon")
        assertEqual(recording.title, "Stop Meeting", "recording menu action should not keep saying Start Meeting")
        assertEqual(recording.symbolName, "stop.circle.fill", "recording menu action should use the stop icon")
        assertEqual(recording.subtitle, "", "recording row should stay quiet — the red tone and timer carry the state")
    }

    runSuite("FirstRunExperience.meetingAction — says Saving and disables Stop after Stop") {
        let saving = FirstRunExperience.meetingAction(
            dictationReady: true,
            meetingsStatus: "Ready",
            isRecording: true,
            isSaving: true
        )
        assertEqual(saving.title, "Saving Meeting…", "the row should say the audio is being saved instead of offering Stop again")
        assertFalse(saving.isEnabled, "a second click while saving would do nothing, so the row should be disabled")
        assertEqual(saving.subtitle, "", "the saving row should stay quiet")

        let notRecording = FirstRunExperience.meetingAction(
            dictationReady: true,
            meetingsStatus: "Ready",
            isRecording: false,
            isSaving: true
        )
        assertEqual(notRecording.title, "Record Meeting", "isSaving alone should not change the idle row")
    }

    runSuite("FirstRunExperience.meetingAction — exposes retry copy after meeting tool failure") {
        let failed = FirstRunExperience.meetingAction(
            dictationReady: true,
            meetingsStatus: "Failed"
        )
        let lazy = FirstRunExperience.meetingAction(
            dictationReady: false,
            meetingsStatus: "On demand"
        )

        assertEqual(
            failed.subtitle,
            "Couldn't load the voice model for meetings. Try again.",
            "failed meeting warmup should name meetings, not dictation, and offer a retry path"
        )
        assertEqual(lazy.subtitle, "Sets up the first time you use it", "cold startup should explain lazy meeting setup")
    }

    runSuite("FirstRunExperience.dictationAction — stays enabled while dictation is still downloading") {
        let state = FirstRunExperience.dictationAction(for: .downloading(progress: 0.35))

        assertTrue(state.isEnabled, "dictation should stay reachable while the local model downloads")
        assertEqual(
            state.subtitle,
            "Downloading the voice model, one time",
            "dictation row should explain the one-time background wait"
        )
    }

    runSuite("FirstRunExperience.dictationAction — failed model setup still offers retry") {
        let state = FirstRunExperience.dictationAction(for: .failed("load failed"))

        assertTrue(state.isEnabled, "dictation retry should stay available after local model setup fails")
        assertEqual(state.subtitle, "Couldn't load the voice model. Try again.", "failed dictation row should explain retry behavior")
    }

    runSuite("FirstRunExperience.dictationAction — offers Stop while dictating") {
        let state = FirstRunExperience.dictationAction(for: .ready, isDictating: true)

        assertEqual(state.title, "Stop Dictation", "a Start row that does nothing mid-dictation was a dead click")
        assertTrue(state.isEnabled, "stop must stay clickable")
        assertEqual(state.symbolName, "checkmark.circle.fill", "the menu bar labels it Done, so it shows a checkmark, not a second stop square")
        assertEqual(state.subtitle, "", "the stop row needs no subtitle")
        assertEqual(
            FirstRunExperience.dictationAction(for: .ready).title,
            "Start Dictation",
            "idle keeps the start row"
        )
    }

    runSuite("FirstRunExperience.meetingAction — stays enabled while meetings load in the background") {
        let state = FirstRunExperience.meetingAction(
            dictationReady: true,
            meetingsStatus: "Loading"
        )

        assertTrue(state.isEnabled, "meeting row should stay reachable while background warmup continues")
        assertEqual(
            state.subtitle,
            "Loading the voice model for meetings",
            "meeting row should explain why it is not fully ready yet"
        )
    }

    runSuite("FirstRunExperience.modelCard — names the model and download source during first-run") {
        let card = FirstRunExperience.modelCard(for: .downloading(progress: 0.5))

        assertEqual(card.title, "Downloading Parakeet TDT V3", "model card should name the active first-run step and the model")
        assertTrue(
            card.detail.contains("huggingface.co"),
            "model card should tell the user where the model is being downloaded from"
        )
        assertTrue(
            card.detail.contains("normal Transcripted updates do not download it again"),
            "model card should explain that app updates reuse the cached model"
        )
        assertTrue(
            card.detail.contains("on this Mac") || card.detail.contains("locally"),
            "model card should reassure the user the model stays local"
        )
        assertEqual(card.status, "50% complete", "model card should surface live progress")
        assertNotNil(card.progress, "model card should show a progress bar during downloads")
    }

    runSuite("FirstRunExperience.modelCard — clamps displayed download progress") {
        let belowZero = FirstRunExperience.modelCard(for: .downloading(progress: -0.2))
        let aboveComplete = FirstRunExperience.modelCard(for: .downloading(progress: 1.3))

        assertEqual(belowZero.status, "Starting download", "negative progress should not render a jumpy negative percentage")
        assertEqual(aboveComplete.status, "100% complete", "over-complete progress should keep the label bounded")
    }

    runSuite("FirstRunExperience.modelCard — names Parakeet TDT V3 in ready state") {
        let card = FirstRunExperience.modelCard(for: .ready)

        assertTrue(card.title.contains("Parakeet TDT V3"), "ready card should tell the user which model is running")
    }

    runSuite("FirstRunExperience.modelCard — explains on-demand model loading") {
        let card = FirstRunExperience.modelCard(for: .notLoaded)

        assertEqual(card.status, "On demand", "not-loaded model state should be presented as intentional lazy loading")
        assertTrue(
            card.detail.contains("isn't on this Mac yet"),
            "not-loaded model detail should say the model still needs downloading"
        )
        assertTrue(
            card.detail.contains("One-time ~600 MB download"),
            "not-loaded model detail should warn about the first Parakeet download size"
        )
        assertNil(card.progress, "on-demand model state should not show fake startup progress")
    }

    runSuite("FirstRunExperience.modelCard — Parakeet Ultra says missing only when it is missing") {
        let missing = FirstRunExperience.modelCard(
            for: .failed(ParakeetLocalModelError.notInstalled.localizedDescription),
            model: .parakeetUltraExperimental,
            isLocallyInstalled: false
        )
        assertEqual(missing.status, "Not installed", "a missing script install should say so")
        assertFalse(missing.detail.contains("Retry download"), "a script-installed model has nothing to download")

        let brokenLoad = FirstRunExperience.modelCard(
            for: .failed(ParakeetLocalModelError.loadFailed.localizedDescription),
            model: .parakeetUltraExperimental,
            isLocallyInstalled: true
        )
        assertEqual(brokenLoad.status, "Retry needed", "an installed model that failed to load needs a retry, not a reinstall")
        assertTrue(brokenLoad.detail.contains("is installed"), "the card should show why the load failed")
        assertFalse(brokenLoad.title.contains("isn't installed"), "an intact install must not be called missing")

        let rawFailure = FirstRunExperience.modelCard(
            for: .failed("The model at /Users/someone/Library/Encoder.mlmodelc couldn't be compiled."),
            model: .parakeetUltraExperimental,
            isLocallyInstalled: true
        )
        assertFalse(rawFailure.detail.contains("/"), "raw Core ML error text must not reach the Ultra card")
        assertTrue(rawFailure.detail.contains("is installed"), "an unknown failure still reads as a load failure")

        let idle = FirstRunExperience.modelCard(
            for: .notLoaded,
            model: .parakeetUltraExperimental,
            isLocallyInstalled: true
        )
        assertEqual(idle.status, "On demand", "an installed Ultra waits for first use like the downloaded models")
        assertFalse(idle.detail.contains("download"), "Ultra is never downloaded, so the card must not promise one")
    }

    runSuite("FirstRunExperience.modelCard — explains update-safe model cache when ready") {
        let card = FirstRunExperience.modelCard(for: .ready)

        assertTrue(
            card.detail.contains("app updates don't download it again"),
            "ready model card should explain that future app updates do not redownload the model"
        )
        assertNil(card.progress, "a ready model has no progress, so the Settings card can hide")
    }

    runSuite("FirstRunExperience.modelCard — distinguishes cached files from loaded model") {
        let card = FirstRunExperience.modelCard(for: .cached)

        assertEqual(card.status, "Cached", "cached model card should not look like a missing download")
        assertTrue(
            card.detail.contains("loads into memory"),
            "cached model copy should explain that dictation still loads the files on first use"
        )
        assertNil(card.progress, "cached files should not show fake download progress")
    }

    runSuite("FirstRunExperience.modelCard — failed setup stays concise and retryable") {
        let card = FirstRunExperience.modelCard(
            for: .failed("CoreML failed while reading /Users/example/Library/Application Support/Transcripted/private-model-file")
        )

        assertEqual(card.title, "Couldn't load Parakeet TDT V3", "failed model card should name the affected model")
        assertEqual(card.status, "Retry needed", "failed model card should make the recovery state clear")
        assertEqual(card.tone, .failed, "failed model card should keep the visual failure tone")
        assertNil(card.progress, "failed model setup should not show fake download progress")
        assertTrue(
            card.detail.contains("Local voice setup needs another try"),
            "failed model card should lead with a plain-language recovery cue"
        )
        assertTrue(
            card.detail.contains("Retry download"),
            "failed model card should name the retry action"
        )
        assertFalse(
            card.detail.contains("/Users/example"),
            "failed model card should not expose raw local diagnostic paths in onboarding"
        )
    }

    runSuite("FirstRunExperience.modelCard — names Whisper when it is selected") {
        let card = FirstRunExperience.modelCard(
            for: .downloading(progress: 0.25),
            model: .whisperLargeV3Turbo
        )

        assertEqual(card.title, "Downloading Whisper Large V3 Turbo", "advanced model card should name Whisper")
        assertTrue(card.detail.contains("~632 MB"), "Whisper Turbo card should show the expected model size")
        assertEqual(card.status, "25% complete", "Whisper card should keep progress behavior")
    }

    runSuite("FirstRunExperience.modelCard — Cohere Nano and Cohere Transcribe 2B show their sizes and failure details") {
        let twoBDownloading = FirstRunExperience.modelCard(
            for: .downloading(progress: 0.5),
            model: .cohereTranscribe2B,
            physicalMemoryBytes: 16 << 30
        )
        assertEqual(twoBDownloading.title, "Downloading Cohere Transcribe 2B")
        assertTrue(twoBDownloading.detail.contains("~2.4 GB"), "Cohere 2B card should show ~2.4 GB download size")
        assertEqual(twoBDownloading.status, "50% complete")

        for model in [TranscriptionModelChoice.cohereNano, .cohereTranscribe2B] {
            let reason = "\(model.title) couldn't download. Check your connection and try again."
            let failed = FirstRunExperience.modelCard(for: .failed(reason), model: model, physicalMemoryBytes: 16 << 30)
            assertEqual(failed.title, "Couldn't load \(model.title)")
            assertEqual(failed.detail, reason, "\(model.title) should surface its specific failure detail")
            assertEqual(failed.tone, .failed)
        }
    }

    runSuite("A Cohere Transcribe 2B pick on a Mac under 16 GB says it needs 16 GB and offers another model, never a retry") {
        let eightGB: UInt64 = 8 << 30
        let sixteenGB: UInt64 = 16 << 30
        let refusal = TranscriptionModelVisibilityPolicy.cohereLoadRefusal(
            for: .transcribe2B, physicalMemoryBytes: eightGB
        ) ?? ""
        assertFalse(refusal.isEmpty, "the load gate itself still refuses the 2B on 8 GB")

        // A synced or managed 2B pick reaches an 8 GB Mac in any state: idle,
        // refused by the loader, or with files copied over.
        for state in [ParakeetModelState.notLoaded, .failed(refusal), .cached] {
            let card = FirstRunExperience.modelCard(
                for: state, model: .cohereTranscribe2B, physicalMemoryBytes: eightGB
            )
            assertEqual(card.status, "Needs 16 GB", "the card names the real blocker, not a retry")
            assertTrue(card.title.contains("16 GB"), "the title says the 2B needs 16 GB of memory")
            assertTrue(card.detail.contains(TranscriptionModelChoice.cohereNano.title), "the detail names Nano as the way out")
            assertTrue(card.detail.contains(TranscriptionModelChoice.parakeetTDTv3.title), "the detail names the default model too")
            assertFalse(card.detail.lowercased().contains("retry"), "nothing invites a retry that can't work")
            assertEqual(card.tone, .failed, "it still needs the person, so Home and Settings surface it")
            assertNil(card.progress)

            let action = FirstRunExperience.modelStatusAction(
                for: state, model: .cohereTranscribe2B, isLocallyInstalled: true, physicalMemoryBytes: eightGB
            )
            assertEqual(action, .pickModel(.cohereNano, title: "Use Cohere Nano"),
                        "the button switches to Nano instead of retrying the 2B")
        }

        // At 16 GB the 2B is allowed, so a failed download is a real retry.
        let failedDownload = ParakeetModelState.failed("Cohere Transcribe 2B couldn't download. Check your connection and try again.")
        let bigCard = FirstRunExperience.modelCard(
            for: failedDownload, model: .cohereTranscribe2B, physicalMemoryBytes: sixteenGB
        )
        assertEqual(bigCard.status, "Retry needed", "a 16 GB Mac keeps the normal failure card")
        assertEqual(
            FirstRunExperience.modelStatusAction(
                for: failedDownload, model: .cohereTranscribe2B, isLocallyInstalled: true, physicalMemoryBytes: sixteenGB
            ),
            .load(title: "Retry download")
        )
        assertEqual(
            FirstRunExperience.modelStatusAction(
                for: .notLoaded, model: .cohereTranscribe2B, isLocallyInstalled: true, physicalMemoryBytes: sixteenGB
            ),
            .load(title: "Download now")
        )

        // The memory gate is the 2B's alone: Nano on 8 GB still retries.
        assertEqual(
            FirstRunExperience.modelStatusAction(
                for: failedDownload, model: .cohereNano, isLocallyInstalled: true, physicalMemoryBytes: eightGB
            ),
            .load(title: "Retry download")
        )
        assertEqual(
            FirstRunExperience.modelCard(for: .failed("x"), model: .cohereNano, physicalMemoryBytes: eightGB).status,
            "Retry needed"
        )
    }

    runSuite("The voice model button matches what the selected model can do") {
        func title(_ state: ParakeetModelState, _ model: TranscriptionModelChoice = .parakeetTDTv3,
                   installed: Bool = true) -> String? {
            FirstRunExperience.modelStatusAction(
                for: state, model: model, isLocallyInstalled: installed, physicalMemoryBytes: 16 << 30
            )?.title
        }
        assertEqual(title(.notLoaded), "Download now")
        assertEqual(title(.cached), "Load now")
        assertEqual(title(.failed("boom")), "Retry download")
        assertNil(title(.downloading(progress: 0.3)), "nothing to press while it downloads")
        assertNil(title(.loading))
        assertNil(title(.ready))
        assertEqual(title(.notLoaded, .parakeetUltraExperimental, installed: false), "Check again",
                    "a missing script install can only be checked again")
        assertEqual(title(.failed("boom"), .parakeetUltraExperimental), "Try again")
        assertEqual(title(.notLoaded, .parakeetUltraExperimental), "Load now")
    }

    runSuite("FirstRunExperience.onboardingDoneModelPresentation — Done only says You're set once the model is on this Mac") {
        for state in [ParakeetModelState.ready, .cached] {
            let done = FirstRunExperience.onboardingDoneModelPresentation(for: state)
            assertEqual(done.headline, "You're set.", "a ready or cached model should keep the plain Done headline")
            assertNil(done.statusLine, "a ready model needs no status line")
            assertNil(done.progress, "a ready model needs no progress bar")
        }

        let downloading = FirstRunExperience.onboardingDoneModelPresentation(for: .downloading(progress: 0.42))
        assertEqual(downloading.headline, "Almost set.", "a downloading model should not read as done")
        assertTrue(downloading.statusLine?.contains("42% complete") == true, "the status line should show download progress")
        assertTrue(downloading.progress != nil, "a download should show a progress bar")
        assertTrue(downloading.detail?.contains("keeps going after you click Done") == true, "people should know they can close setup")
        assertFalse(downloading.isFailed, "a download in progress is not a failure")

        let notLoaded = FirstRunExperience.onboardingDoneModelPresentation(for: .notLoaded)
        assertEqual(notLoaded.headline, "Almost set.", "a model that hasn't started yet is not ready either")
        assertTrue(notLoaded.statusLine?.hasPrefix("Getting ") == true, "the not-started line should say the model is being readied")

        let loading = FirstRunExperience.onboardingDoneModelPresentation(for: .loading)
        assertTrue(loading.statusLine?.contains("Almost ready") == true, "loading should say it's almost ready")

        let failed = FirstRunExperience.onboardingDoneModelPresentation(for: .failed("boom"))
        assertTrue(failed.isFailed, "a failed load should be marked as failed")
        assertEqual(failed.headline, "Almost set.", "a failed model should not read as done")
        assertTrue(failed.detail?.contains("voice model in Settings") == true, "a failed load should say where to retry")
        assertFalse(failed.detail?.contains("boom") == true, "raw engine errors should not reach setup")
    }
}
