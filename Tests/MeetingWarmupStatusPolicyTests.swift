import Foundation

func testMeetingWarmupStatusPolicy() {
    runSuite("Ready dictation and diarization never hide a separate meeting speech model failure") {
        let status = MeetingWarmupStatusPolicy.status(
            dictationState: .ready,
            meetingState: .ready,
            isMeetingWarmupInFlight: false,
            shouldSurfaceMeetingWarmupFailure: true,
            separateMeetingSpeechState: .failed("Could not load the meeting speech model.")
        )

        assertEqual(status.dictationStatus, "Ready")
        assertEqual(status.meetingsStatus, "Failed")
        assertFalse(status.isReadyForMenuHeader)
    }

    runSuite("A separate meeting speech model must finish loading before meetings are ready") {
        let cached = MeetingWarmupStatusPolicy.status(
            dictationState: .ready,
            meetingState: .ready,
            isMeetingWarmupInFlight: false,
            shouldSurfaceMeetingWarmupFailure: false,
            separateMeetingSpeechState: .cached
        )
        let ready = MeetingWarmupStatusPolicy.status(
            dictationState: .ready,
            meetingState: .ready,
            isMeetingWarmupInFlight: false,
            shouldSurfaceMeetingWarmupFailure: false,
            separateMeetingSpeechState: .ready
        )

        assertEqual(cached, .dictationReadyMeetingsOnDemand)
        assertEqual(ready, .ready)
    }

    runSuite("A requested meeting model failure is visible while dictation is cached") {
        let status = MeetingWarmupStatusPolicy.status(
            dictationState: .cached,
            meetingState: .ready,
            isMeetingWarmupInFlight: false,
            shouldSurfaceMeetingWarmupFailure: true,
            separateMeetingSpeechState: .failed("Could not load the meeting speech model.")
        )

        assertEqual(status.dictationStatus, "Cached")
        assertEqual(status.meetingsStatus, "Failed")
        assertFalse(status.isReadyForMenuHeader)
    }

    runSuite("A separately started meeting model download shows as loading") {
        let status = MeetingWarmupStatusPolicy.status(
            dictationState: .ready,
            meetingState: .ready,
            isMeetingWarmupInFlight: false,
            shouldSurfaceMeetingWarmupFailure: false,
            separateMeetingSpeechState: .downloading(progress: 0.5)
        )

        assertEqual(status.dictationStatus, "Ready")
        assertEqual(status.meetingsStatus, "Loading")
        assertFalse(status.isReadyForMenuHeader)
    }

    runSuite("MeetingWarmupStatusPolicy.status — keeps background meeting warmup failures quiet") {
        let status = MeetingWarmupStatusPolicy.status(
            dictationState: .ready,
            meetingState: .failed("Could not establish a secure connection to the download server."),
            isMeetingWarmupInFlight: false,
            shouldSurfaceMeetingWarmupFailure: false
        )

        assertEqual(status.subtitle, "Meetings load when started", "background startup failures should not become visible meeting errors")
        assertEqual(status.meetingsStatus, "On demand", "quiet meeting warmup failures should fall back to lazy meeting copy")
        assertTrue(status.isReadyForMenuHeader, "quiet meeting warmup failures should not make the menu header look broken")
    }

    runSuite("MeetingWarmupStatusPolicy.status — surfaces user-requested meeting warmup failures") {
        let status = MeetingWarmupStatusPolicy.status(
            dictationState: .ready,
            meetingState: .failed("Could not establish a secure connection to the download server."),
            isMeetingWarmupInFlight: false,
            shouldSurfaceMeetingWarmupFailure: true
        )

        assertEqual(status.subtitle, "Meeting transcription models failed to load", "explicit meeting setup should show the failure")
        assertEqual(status.meetingsStatus, "Failed", "the meeting action should offer retry copy after visible failure")
        assertFalse(status.isReadyForMenuHeader, "visible meeting failures should not let the menu header claim Transcripted is ready")
    }

    runSuite("MeetingWarmupStatusPolicy.status — shows meeting loading while warmup is visible") {
        let status = MeetingWarmupStatusPolicy.status(
            dictationState: .ready,
            meetingState: .loading,
            isMeetingWarmupInFlight: true,
            shouldSurfaceMeetingWarmupFailure: false
        )

        assertEqual(status.subtitle, "Loading transcription", "visible warmup should still show loading copy")
        assertEqual(status.meetingsStatus, "Loading", "meeting status should track visible loading")
    }

    runSuite("MeetingWarmupStatusPolicy.status — stale meeting loading does not block ready UI") {
        let status = MeetingWarmupStatusPolicy.status(
            dictationState: .ready,
            meetingState: .loading,
            isMeetingWarmupInFlight: false,
            shouldSurfaceMeetingWarmupFailure: false
        )

        assertEqual(status, .ready, "a stale loading flag without active warmup should not leave the menu stuck")
    }

    runSuite("MeetingWarmupStatusPolicy.status — visible meeting startup begins before the model state flips") {
        let status = MeetingWarmupStatusPolicy.status(
            dictationState: .ready,
            meetingState: .notLoaded,
            isMeetingWarmupInFlight: true,
            shouldSurfaceMeetingWarmupFailure: false
        )

        assertEqual(status.subtitle, "Loading transcription", "user-started meeting setup should show startup copy immediately")
        assertEqual(status.meetingsStatus, "Starting", "not-loaded but in-flight meeting warmup should not look idle")
        assertFalse(status.isReadyForMenuHeader, "active meeting warmup should not claim full readiness")
    }

    runSuite("MeetingWarmupStatusPolicy.status — explains lazy meeting loading") {
        let status = MeetingWarmupStatusPolicy.status(
            dictationState: .ready,
            meetingState: .notLoaded,
            isMeetingWarmupInFlight: false,
            shouldSurfaceMeetingWarmupFailure: false
        )

        assertEqual(status.title, "Dictation is ready", "dictation-ready startup should not claim meeting models are resident")
        assertEqual(status.subtitle, "Meetings load when started", "lazy meeting startup should be explicit")
        assertEqual(status.meetingsStatus, "On demand", "meeting status should show the lazy model policy")
    }

    runSuite("MeetingWarmupStatusPolicy.status — explains lazy dictation loading") {
        let status = MeetingWarmupStatusPolicy.status(
            dictationState: .notLoaded,
            meetingState: .notLoaded,
            isMeetingWarmupInFlight: false,
            shouldSurfaceMeetingWarmupFailure: false
        )

        assertEqual(status.title, "Transcripted is ready", "lazy default launch should not look like stuck startup work")
        assertEqual(status.subtitle, "Dictation and meetings load when started", "lazy model loading should be explicit")
        assertTrue(status.isReadyForMenuHeader, "lazy model loading should not make the menu header look stuck")
        assertTrue(
            status.detail.contains("outside app updates"),
            "lazy model copy should explain the one-time cache survives normal app updates"
        )
        assertEqual(status.dictationStatus, "On demand", "dictation status should show the lazy model policy")
        assertEqual(status.meetingsStatus, "On demand", "meeting status should show the lazy model policy")
    }

    runSuite("MeetingWarmupStatusPolicy.status — explains one-time dictation download") {
        let status = MeetingWarmupStatusPolicy.status(
            dictationState: .downloading(progress: 0),
            meetingState: .notLoaded,
            isMeetingWarmupInFlight: false,
            shouldSurfaceMeetingWarmupFailure: false
        )

        assertEqual(status.dictationStatus, "Downloading", "zero-progress Parakeet downloads should not pretend to have exact percent progress")
        assertFalse(status.isReadyForMenuHeader, "real downloads should still surface as in-progress work")
        assertTrue(
            status.detail.contains("One-time download"),
            "download copy should say the download only happens once"
        )
    }

    runSuite("MeetingWarmupStatusPolicy.status — clamps over-complete download copy") {
        let status = MeetingWarmupStatusPolicy.status(
            dictationState: .downloading(progress: 1.35),
            meetingState: .notLoaded,
            isMeetingWarmupInFlight: false,
            shouldSurfaceMeetingWarmupFailure: false
        )

        assertEqual(status.dictationStatus, "Downloading 100%", "first-run download copy should never show impossible percentages")
        assertTrue(status.progress <= 0.62, "download progress bar should stay in the bounded warmup range")
    }

    runSuite("MeetingWarmupStatusPolicy.status — shows cached dictation files without fake readiness") {
        let status = MeetingWarmupStatusPolicy.status(
            dictationState: .cached,
            meetingState: .notLoaded,
            isMeetingWarmupInFlight: false,
            shouldSurfaceMeetingWarmupFailure: false
        )

        assertEqual(status.dictationStatus, "Cached", "cached dictation files should have their own status")
        assertTrue(status.isReadyForMenuHeader, "cached files should not make the menu header look stuck or not ready")
        assertTrue(
            status.detail.contains("It loads the first time you dictate"),
            "cached copy should not claim the speech model is already loaded"
        )
    }

    runSuite("MeetingWarmupStatusPolicy.status — transitions from cached files to active loading copy") {
        let cached = MeetingWarmupStatusPolicy.status(
            dictationState: .cached,
            meetingState: .notLoaded,
            isMeetingWarmupInFlight: false,
            shouldSurfaceMeetingWarmupFailure: false
        )
        let loading = MeetingWarmupStatusPolicy.status(
            dictationState: .loading,
            meetingState: .notLoaded,
            isMeetingWarmupInFlight: false,
            shouldSurfaceMeetingWarmupFailure: false
        )

        assertEqual(cached.dictationStatus, "Cached", "cached model files should stay distinct from a resident model")
        assertEqual(loading.dictationStatus, "Loading", "active first-use loading should surface as loading")
        assertFalse(loading.isReadyForMenuHeader, "active model loading should not be treated as ready")
    }

    runSuite("MeetingWarmupStatusPolicy.status — dictation failures still take priority") {
        let status = MeetingWarmupStatusPolicy.status(
            dictationState: .failed("Model load failed"),
            meetingState: .failed("Meeting load failed"),
            isMeetingWarmupInFlight: false,
            shouldSurfaceMeetingWarmupFailure: false
        )

        assertEqual(status.subtitle, "The local dictation model failed to load", "dictation failure copy should remain unchanged")
        assertEqual(status.meetingsStatus, "Waiting", "meeting setup should wait until dictation is available")
        assertTrue(
            status.detail.hasPrefix("Try dictation again, or press Retry download in Settings → Voice model."),
            "the next step comes first, and names the card a failed model shows at the top of Settings"
        )
        assertTrue(status.detail.hasSuffix("Model load failed"), "the loader message stays, after the instruction")
    }
}
