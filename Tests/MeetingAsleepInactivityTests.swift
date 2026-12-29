// MeetingAsleepInactivityTests.swift
// The "No sound" stop on a sleeping Mac: a closed lid is not a bad audio
// route, so a meeting left recording ends and saves instead of hanging on.

import Foundation

@MainActor
func testMeetingAsleepInactivity() async {
    let silence = MeetingAudioInactivityWarning(inactiveDuration: 600, countdownSeconds: 30)
    let headphones = ["system_status": "silent", "output_device_class": "bluetooth"]

    await runSuite("MeetingAudioInactivityRecoveryPolicy — a sleeping Mac explains the silence") {
        let asleep = MeetingAudioInactivityRecoveryPolicy.warning(
            from: silence, durationSeconds: 3_600, diagnostics: headphones, macIsAsleep: true
        )
        assertEqual(asleep.kind, .noAudio, "sleep is not a degraded route")
        assertTrue(asleep.automaticStopAllowed, "the meeting may end and save")
    }

    await runSuite("MeetingAudioInactivityRecoveryPolicy — silence on a Mac in use keeps the route check") {
        let awake = MeetingAudioInactivityRecoveryPolicy.warning(
            from: silence, durationSeconds: 3_600, diagnostics: headphones
        )
        assertEqual(awake.kind, .degradedRoute, "silent call audio over Bluetooth may be a lost route")
        assertFalse(awake.automaticStopAllowed, "a possibly broken route never ends a meeting by itself")
    }
}
