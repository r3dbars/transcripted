import AppKit

@MainActor
func testMenuBarPrimaryButtonTitle() {
    runSuite("MenuBarPrimaryButtonTitle shortens every title the two buttons can show") {
        let meetingTitles = [
            FirstRunExperience.meetingAction(dictationReady: true, meetingsStatus: "Ready").title,
            FirstRunExperience.meetingAction(dictationReady: true, meetingsStatus: "Ready", isRecording: true).title,
            FirstRunExperience.meetingAction(dictationReady: true, meetingsStatus: "Ready", isRecording: true, isSaving: true).title,
        ]
        assertEqual(
            meetingTitles.map(MenuBarPrimaryButtonTitle.short(for:)),
            ["Record", "Stop", "Saving…"],
            "meeting button titles should be short enough to share a row"
        )

        let dictationTitles = [
            FirstRunExperience.dictationAction(for: .ready).title,
            FirstRunExperience.dictationAction(for: .ready, isDictating: true).title,
        ]
        assertEqual(
            dictationTitles.map(MenuBarPrimaryButtonTitle.short(for:)),
            ["Dictate", "Done"],
            "dictation button titles should be short enough to share a row"
        )
    }

    runSuite("MenuBarPrimaryButtonTitle passes unknown titles through") {
        assertEqual(
            MenuBarPrimaryButtonTitle.short(for: "Something New"),
            "Something New",
            "a title without a short form should show as-is rather than blank"
        )
    }
    runSuite("Equal menu buttons show both default shortcuts at popover width") {
        _ = NSApplication.shared
        let width = MenuTokens.panelWidth - MenuTokens.innerPadding * 2
        let primary = MenuBarPrimaryActionsView(
            frame: NSRect(x: 0, y: 0, width: width, height: MenuTokens.minimumHitTargetSize)
        )
        primary.update(
            dictationTrailing: "Right ⌥",
            meetingTrailing: "⌥M",
            dictationState: FirstRunExperience.dictationAction(for: .ready),
            meetingState: FirstRunExperience.meetingAction(dictationReady: true, meetingsStatus: "Ready"),
            isMeetingRecording: false
        )
        primary.layoutSubtreeIfNeeded()

        let rows = primary.keyboardFocusableRows
        assertEqual(rows[0].frame.width, rows[1].frame.width, "both buttons should have equal width")
        assertEqual(rows[0].accessibilityLabel(), "Record Meeting", "VoiceOver should hear the full meeting action")
        assertEqual(rows[0].accessibilityValue() as? String, "⌥M", "VoiceOver should hear the meeting shortcut")
        for (row, shortcut) in zip(rows, ["⌥M", "Right ⌥"]) {
            let label = row.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == shortcut }
            assertTrue(label?.isHidden == false, "the \(shortcut) shortcut should be visible")
            assertTrue(label.map { row.bounds.contains($0.frame) } == true, "the shortcut should stay within the row")
        }
    }

    runSuite("Pending meeting starts and active dictations suppress their start shortcuts") {
        _ = NSApplication.shared
        let primary = MenuBarPrimaryActionsView(frame: .zero)
        let meeting = FirstRunExperience.meetingAction(dictationReady: true, meetingsStatus: "Ready", isRecording: true)
        let dictation = FirstRunExperience.dictationAction(for: .ready, isDictating: true)
        primary.update(
            dictationTrailing: "Right ⌥",
            meetingTrailing: "0:00",
            dictationState: dictation,
            meetingState: meeting,
            isMeetingRecording: false,
            isDictating: true,
            capturePhase: .starting
        )

        let rows = primary.keyboardFocusableRows
        assertEqual(rows[0].smokeSnapshot.displayTitle, "Starting…", "the meeting button should reflect the pending start")
        assertEqual(rows[0].accessibilityLabel(), "Stop Meeting", "the pending start can still be stopped")
        assertEqual(rows[0].accessibilityValue() as? String, nil, "there is no timer during setup")
        assertEqual(rows[1].smokeSnapshot.displayTitle, "Done", "active dictation should offer Done")
        assertEqual(rows[1].accessibilityLabel(), "Stop Dictation", "VoiceOver should hear what Done stops")
        assertEqual(rows[1].accessibilityValue() as? String, nil, "Done should not advertise the start shortcut")
        assertMenuBarIconTint(rows[0], MenuTokens.buttonTextNS, "starting stays neutral")
        assertMenuBarIconTint(rows[1], MenuTokens.statusRecordingOnFillNS, "dictation shows the live recording cue")

        primary.update(
            dictationTrailing: "Right ⌥",
            meetingTrailing: "0:00",
            dictationState: dictation,
            meetingState: meeting,
            isMeetingRecording: true,
            isDictating: true,
            capturePhase: .recording
        )
        assertEqual(rows[0].smokeSnapshot.displayTitle, "Stop", "steady capture should show Stop")
        assertMenuBarIconTint(rows[0], MenuTokens.statusRecordingOnFillNS, "steady capture shows the live recording cue")
        assertEqual(rows[0].accessibilityValue() as? String, "0:00", "VoiceOver should hear the recording timer")
        primary.updateMeetingTrailing("0:01")
        assertEqual(rows[0].accessibilityValue() as? String, "0:01", "timer ticks should refresh the AX value")
    }
}

@MainActor
private func assertMenuBarIconTint(_ row: MenuBarActionRowView, _ color: NSColor, _ message: String) {
    let icon = row.subviews.flatMap(\.subviews).compactMap { $0 as? NSImageView }.first
    let tint = icon?.contentTintColor.map { row.menuResolvedCGColor($0) }
    assertEqual(tint, row.menuResolvedCGColor(color), message)
}
