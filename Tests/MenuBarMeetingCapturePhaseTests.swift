func testMenuBarMeetingCapturePhase() {
    runSuite("MenuBarMeetingCapturePhase — only live capture states have a phase") {
        assertEqual(MenuBarMeetingCapturePhase.resolve(.startingRecording), .starting, "mic engaging should read as starting")
        assertEqual(MenuBarMeetingCapturePhase.resolve(.recording), .recording, "steady capture should read as recording")
        assertEqual(MenuBarMeetingCapturePhase.resolve(.stoppingRecording), .saving, "capture teardown should read as saving")
        assertEqual(MenuBarMeetingCapturePhase.resolve(.idle), nil, "idle has no capture phase")
        assertEqual(MenuBarMeetingCapturePhase.resolve(.loadingModels), nil, "loading models has no capture phase")
        assertEqual(MenuBarMeetingCapturePhase.resolve(.ready), nil, "ready has no capture phase")
        assertEqual(MenuBarMeetingCapturePhase.resolve(.transcribing), nil, "transcribing after stop is not a live capture")
        assertEqual(MenuBarMeetingCapturePhase.resolve(.error("boom")), nil, "an error is not a live capture")
    }

    runSuite("MenuBarMeetingCapturePhase — header copy") {
        assertEqual(MenuBarMeetingCapturePhase.starting.headerText, "Starting…", "starting should not claim to be recording yet")
        assertEqual(MenuBarMeetingCapturePhase.recording.headerText, "Recording", "steady capture keeps the Recording label")
        assertEqual(MenuBarMeetingCapturePhase.saving.headerText, "Saving…", "saving should not claim to still be recording")
    }

    runSuite("MenuBarMeetingMenuAction — a click keeps its meaning when the state moves before it runs") {
        assertEqual(
            MenuBarMeetingMenuAction.confirmed(.stop, in: .transcribing),
            nil,
            "a Stop that lands after the capture ended on its own must not start a new recording"
        )
        assertEqual(MenuBarMeetingMenuAction.confirmed(.stop, in: .ready), nil, "a Stop never becomes a Start")
        assertEqual(MenuBarMeetingMenuAction.confirmed(.stop, in: .error("boom")), nil, "a Stop after a capture error does nothing")
        assertEqual(MenuBarMeetingMenuAction.confirmed(.stop, in: .recording), .stop, "a Stop while recording stops")
        assertEqual(MenuBarMeetingMenuAction.confirmed(.stop, in: .stoppingRecording), .stop, "a Stop while saving joins the stop")
        assertEqual(
            MenuBarMeetingMenuAction.confirmed(.stopJoiningPendingStart, in: .recording),
            .stop,
            "a Stop clicked while starting stops the capture once it is recording"
        )
        assertEqual(
            MenuBarMeetingMenuAction.confirmed(.stopJoiningPendingStart, in: .startingRecording),
            .stopJoiningPendingStart,
            "a Stop while the mic engages still joins the pending start"
        )
        assertEqual(MenuBarMeetingMenuAction.confirmed(.start, in: .ready), .start, "a Start when nothing records starts")
        assertEqual(MenuBarMeetingMenuAction.confirmed(.start, in: .idle), .start, "a Start before models load still starts")
        assertEqual(
            MenuBarMeetingMenuAction.confirmed(.start, in: .startingRecording),
            nil,
            "a Start must not stop a capture that began meanwhile"
        )
        assertEqual(MenuBarMeetingMenuAction.confirmed(.start, in: .recording), nil, "a Start never becomes a Stop")
    }
}
