import Foundation

func testMeetingCaptureCompletionPolicy() {
    runSuite("MeetingCaptureCompletionPolicy accepts the current explicit stop") {
        assertEqual(
            MeetingCaptureCompletionPolicy.disposition(
                completionGeneration: 12,
                expectedStopGeneration: 12,
                currentAudioGeneration: 12
            ),
            .expectedStop,
            "the completion for the current stop should resume its own continuation"
        )
    }

    runSuite("MeetingCaptureCompletionPolicy identifies an unexpected current stop") {
        assertEqual(
            MeetingCaptureCompletionPolicy.disposition(
                completionGeneration: 12,
                expectedStopGeneration: nil,
                currentAudioGeneration: 12
            ),
            .unexpectedCurrentStop,
            "a current-session completion without a pending stop should use recovery"
        )
    }

    runSuite("MeetingCaptureCompletionPolicy ignores a completion from an older recording") {
        assertEqual(
            MeetingCaptureCompletionPolicy.disposition(
                completionGeneration: 12,
                expectedStopGeneration: 14,
                currentAudioGeneration: 14
            ),
            .stale,
            "an older completion must not satisfy a newer recording stop"
        )
    }

    runSuite("A user Stop during Core's own stop waits for that stop's finished files") {
        assertEqual(
            MeetingCaptureStopRequestPolicy.action(
                isRecording: false,
                inFlightStopGeneration: 21,
                inFlightStopAlreadyTimedOut: false
            ),
            .joinCoreStop(generation: 21),
            "isRecording flips false before Core closes the WAVs, so the in-flight stop must be joined"
        )
        assertEqual(
            MeetingCaptureStopRequestPolicy.action(
                isRecording: true,
                inFlightStopGeneration: 21,
                inFlightStopAlreadyTimedOut: false
            ),
            .joinCoreStop(generation: 21),
            "a Core stop that has not reset isRecording yet is joined, not stopped twice"
        )
    }

    runSuite("A Stop with no capture and no Core stop hands back the current files") {
        assertEqual(
            MeetingCaptureStopRequestPolicy.action(
                isRecording: false,
                inFlightStopGeneration: nil,
                inFlightStopAlreadyTimedOut: false
            ),
            .returnCurrentFiles
        )
        assertEqual(
            MeetingCaptureStopRequestPolicy.action(
                isRecording: false,
                inFlightStopGeneration: 21,
                inFlightStopAlreadyTimedOut: true
            ),
            .returnCurrentFiles,
            "a Core stop whose earlier wait timed out already has a late owner"
        )
    }

    runSuite("A Stop during a live recording stops the capture") {
        assertEqual(
            MeetingCaptureStopRequestPolicy.action(
                isRecording: true,
                inFlightStopGeneration: nil,
                inFlightStopAlreadyTimedOut: false
            ),
            .stopCapture
        )
    }

    runSuite("A stop that timed out stays known as timed out until it is delivered") {
        var registry = TimedOutStopCompletionRegistry()
        assertFalse(registry.hasTimedOut(generation: 30))
        registry.register(generation: 30) { _ in }
        assertTrue(registry.hasTimedOut(generation: 30), "a pending late completion counts as timed out")
        assertTrue(registry.expire(generation: 30))
        assertTrue(registry.hasTimedOut(generation: 30), "an expired late completion still counts as timed out")
        assertFalse(registry.hasTimedOut(generation: 31), "a newer stop has not timed out")
    }
}
