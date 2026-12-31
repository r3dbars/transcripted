import Foundation

func testMeetingRouteWarning() {
    runSuite("Meeting start keeps only a running mic with a file and a first buffer") {
        func outcome(
            requiresSystem: Bool = true, running: Bool = true, file: Bool = true,
            mic: Bool = true, system: Bool = false, stage: String = "system_audio",
            error: Bool = true, stopping: Bool = false, deadline: Bool = false
        ) -> MeetingStartSystemAudioFallback {
            MeetingStartSystemAudioFallback.decide(
                requiresSystemAudio: requiresSystem, isRecording: running, micFileReady: file,
                micStreaming: mic, systemStreaming: system, failureStage: stage,
                hasError: error, stopInFlight: stopping, deadlineReached: deadline
            )
        }
        assertEqual(outcome(), .keepMic)
        assertEqual(outcome(running: false), .waitForMic)
        assertEqual(outcome(file: false), .waitForMic)
        assertEqual(outcome(mic: false), .waitForMic)
        assertEqual(outcome(running: false, mic: false, stopping: true), .neitherReady)
        assertEqual(outcome(stopping: true), .neitherReady)
        assertEqual(outcome(mic: false, deadline: true), .neitherReady)
        assertEqual(outcome(file: false, deadline: true), .neitherReady)
        assertEqual(outcome(stage: "unknown", error: false), .normal)
        assertEqual(outcome(stage: "unknown", error: false, deadline: true), .keepMic)
        assertEqual(outcome(mic: false, stage: "unknown", error: false, deadline: true), .neitherReady)
        assertEqual(outcome(stage: "unknown", deadline: true), .normal)
        assertEqual(outcome(stage: "microphone_file", deadline: true), .normal)
        assertEqual(outcome(stage: "microphone_graph"), .normal)
        assertEqual(outcome(system: true, deadline: true), .normal)
        assertEqual(outcome(requiresSystem: false, deadline: true), .normal)
    }

    runSuite("Call audio start warning stays until real signal and keeps degraded health") {
        let warning = MeetingSystemAudioDegradationPolicy.reconcilingStartFailure(current: nil, signalObserved: false)
        assertTrue(warning.shouldPresentPrompt)
        assertEqual(MeetingSystemAudioDegradationCopy.title(for: warning), "Recording only your mic")
        assertTrue(MeetingSystemAudioDegradationCopy.detail(for: warning).contains("Call audio"))
        let dismissed = warning.dismissingPrompt()
        assertEqual(MeetingSystemAudioDegradationPolicy.next(
            current: dismissed, status: .healthy, isRecording: true
        ), dismissed)
        assertEqual(MeetingSystemAudioDegradationPolicy.reconcilingStartFailure(
            current: dismissed, signalObserved: false
        ), dismissed)
        let recovered = MeetingSystemAudioDegradationPolicy.reconcilingStartFailure(
            current: dismissed, signalObserved: true
        )
        assertEqual(recovered.phase, .recovered)
        assertTrue(recovered.degradesSavedCapture)
        assertFalse(recovered.shouldPresentPrompt)
    }

    runSuite("Can't hear the call says how to keep the other side without claiming they were talking") {
        let warning = MeetingSystemAudioDegradationPolicy.reconcilingUnheardPlayback(
            current: nil, notHearingPlayback: true, isRecording: true
        )
        guard let warning else {
            assertTrue(false, "a call the tap can't hear must warn")
            return
        }
        assertTrue(warning.shouldPresentPrompt)
        let detail = MeetingSystemAudioDegradationCopy.detail(for: warning)
        assertTrue(detail.contains("speakers"), "the mic still records, so playing the call aloud saves it")
        assertTrue(detail.contains("If people are talking"), "a quiet call looks the same")
    }

    runSuite("Mic fallback reports the tap failure separately from failed meetings") {
        let tags = SentryEventPolicy.diagnosticTags(
            forEngine: "meeting", event: "meeting_call_audio_start_failed",
            context: ["start_failure_cause": "system_stream_unavailable", "start_failure_stage": "system_audio",
                      "system_tap_step": "start", "system_tap_status": "2003329396", "device_name": "private"]
        )
        assertEqual(tags["start_failure_cause"], "system_stream_unavailable")
        assertEqual(tags["start_failure_stage"], "system_audio")
        assertEqual(tags["system_tap_step"], "start")
        assertEqual(tags["system_tap_status"], "2003329396")
        assertNil(tags["device_name"], "no raw device identity")
    }

    runSuite("A meeting that started without its mic doesn't blame Bluetooth") {
        // A built-in mic can miss the start too, so this warning must not send
        // the person to their headphones, and must say the call is still kept.
        let title = MeetingRouteWarningCopy.title(for: .micNotHeardAtStart)
        let detail = MeetingRouteWarningCopy.detail(for: .micNotHeardAtStart)
        assertFalse((title + detail).contains("Bluetooth"))
        assertTrue(title.contains("mic"), "the title names what is missing")
        assertTrue(detail.contains("keeps recording"), "the detail says the meeting goes on")
    }

    runSuite("The missing-mic warning is counted apart from Bluetooth trouble") {
        assertEqual(MeetingRouteWarning.micNotHeardAtStart.telemetryKind, "mic_not_heard_at_start")
        for warning in [MeetingRouteWarning.switchedToBuiltIn, .builtInUnavailable, .switchFailed] {
            assertEqual(warning.telemetryKind, "bluetooth_route_unstable")
        }
    }
}
