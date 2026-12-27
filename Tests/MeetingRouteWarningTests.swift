import Foundation

func testMeetingRouteWarning() {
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
