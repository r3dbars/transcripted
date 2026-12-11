// SecureKeyboardEntryPolicyTests.swift
// Pure Secure Keyboard Entry warning, suppression, meeting-shortcut, and
// IOKit console-user parsing rules against Sources/Capture/ types.

import Foundation

func testSecureKeyboardEntryPolicy() {
    let obsidian = SecureEventInputSnapshot(isEnabled: true, ownerProcessID: 4242, ownerDisplayName: "Obsidian")
    let terminal = SecureEventInputSnapshot(isEnabled: true, ownerProcessID: 5252, ownerDisplayName: "Terminal")
    let unknownOwner = SecureEventInputSnapshot(isEnabled: true, ownerProcessID: nil, ownerDisplayName: nil)

    func decide(
        previous: SecureEventInputWatchState = .idle,
        snapshot: SecureEventInputSnapshot,
        dictationModifier: Bool = false,
        dictationEnabled: Bool = true,
        dictationKey: String = "F8",
        meetingKey: String? = nil,
        selfPID: Int32 = 77,
        now: TimeInterval = 100
    ) -> (SecureEventInputWatchState, SecureKeyboardEntryDecision) {
        SecureKeyboardEntryWarningPolicy.evaluate(
            previous: previous,
            snapshot: snapshot,
            dictationUsesModifierKey: dictationModifier,
            dictationShortcutsEnabled: dictationEnabled,
            dictationKeyDisplay: dictationKey,
            meetingKeyDisplay: meetingKey,
            selfProcessID: selfPID,
            now: now
        )
    }

    func shownText(_ decision: SecureKeyboardEntryDecision) -> String? {
        if case .show(let text) = decision.notice { return text }
        return nil
    }

    runSuite("SecureKeyboardEntryWarningPolicy — shows once per owner, updates on owner change, clears on release") {
        let (shown, first) = decide(snapshot: obsidian, now: 100)
        assertEqual(
            shownText(first),
            "Shortcuts are blocked until Obsidian releases Secure Keyboard Entry. F8 dictation won't work."
        )
        assertEqual(shown.visibleNotice, shownText(first))
        assertEqual(first.log, SecureKeyboardEntryLogEvent(isEnabled: true, ownerDisplayName: "Obsidian", ownerProcessID: 4242))

        let (repeated, second) = decide(previous: shown, snapshot: obsidian, now: 102.5)
        assertEqual(second.notice, .unchanged, "same owner must not re-show notice")
        assertNil(second.log, "same owner must not re-log")
        assertEqual(repeated.visibleNotice, shown.visibleNotice)

        let (switched, changed) = decide(previous: shown, snapshot: terminal, now: 105)
        assertTrue(shownText(changed)?.contains("Terminal") == true, "new owner replaces old owner in notice")
        assertFalse(shownText(changed)?.contains("Obsidian") == true)
        assertEqual(changed.log, SecureKeyboardEntryLogEvent(isEnabled: true, ownerDisplayName: "Terminal", ownerProcessID: 5252))

        let (released, off) = decide(previous: switched, snapshot: .inactive, now: 110)
        assertEqual(off.notice, .clear, "release clears the visible notice")
        assertNil(released.visibleNotice)
        assertEqual(off.log, SecureKeyboardEntryLogEvent(isEnabled: false, ownerDisplayName: "Terminal", ownerProcessID: 5252))

        let (_, idleAgain) = decide(previous: released, snapshot: .inactive, now: 115)
        assertEqual(idleAgain.notice, .unchanged)
        assertNil(idleAgain.log)

        let (_, unknownDecision) = decide(snapshot: unknownOwner, dictationKey: "  ", now: 100)
        assertEqual(
            shownText(unknownDecision),
            "Shortcuts are blocked until Another app releases Secure Keyboard Entry. Dictation won't work."
        )
    }

    runSuite("SecureKeyboardEntryWarningPolicy — suppresses self-held input and modifier-only dictation bindings") {
        let selfHeld = SecureEventInputSnapshot(isEnabled: true, ownerProcessID: 77, ownerDisplayName: "Transcripted")
        let (_, own) = decide(snapshot: selfHeld, selfPID: 77)
        assertEqual(own.notice, .unchanged, "own process holding secure input must not warn")
        assertNil(own.log)

        let (_, modifierOnly) = decide(snapshot: obsidian, dictationModifier: true, dictationEnabled: true, meetingKey: nil)
        assertEqual(modifierOnly.notice, .unchanged, "modifier-only dictation key stays quiet")
        assertNil(modifierOnly.log)
        assertFalse(
            SecureKeyboardEntryWarningPolicy.shouldPoll(
                dictationUsesModifierKey: true,
                dictationShortcutsEnabled: true,
                meetingShortcutBlocked: false
            )
        )

        let (shown, _) = decide(snapshot: obsidian, now: 100)
        let (switchedToModifier, cleared) = decide(previous: shown, snapshot: obsidian, dictationModifier: true, now: 101)
        assertEqual(cleared.notice, .clear, "switching to a modifier key takes down the notice")
        assertNil(cleared.log, "foreign app still holds secure input, so do not log release")
        assertNil(switchedToModifier.visibleNotice)

        // Re-enabling within logInterval warns again without duplicating the log entry.
        let (_, rewarned) = decide(previous: switchedToModifier, snapshot: obsidian, dictationModifier: false, now: 101.5)
        assertNotNil(shownText(rewarned), "switching back to a blocked key warns immediately")
        assertNil(rewarned.log, "log stays rate-limited inside logInterval")

        let (_, afterInterval) = decide(
            previous: switchedToModifier,
            snapshot: obsidian,
            dictationModifier: false,
            now: 100 + SecureKeyboardEntryWarningPolicy.logInterval + 0.1
        )
        assertNotNil(afterInterval.log, "fresh hold after logInterval logs again")
    }

    runSuite("SecureKeyboardEntryWarningPolicy — warns for non-modifier meeting shortcuts even when dictation is modifier or off") {
        // Right Option = 61 (modifier), M = 46 + Option bit 4 (non-modifier).
        let modifierDictation = PhysicalShortcutBinding(action: .dictationPushToTalk, binding: .init(keyCode: 61))
        let meeting = PhysicalDictationTriggerBinding(keyCode: 46, modifiers: 4)
        let registered = PhysicalShortcutMatcher.configuredBindings(dictation: modifierDictation, meeting: meeting)
        let meetingDisplay = SecureKeyboardEntryWarningPolicy.meetingKeyDisplay(in: registered)
        assertEqual(meetingDisplay, "⌥M")

        let modifierMeetingOnly = [PhysicalShortcutBinding(action: .meeting, binding: .init(keyCode: 61))]
        assertNil(SecureKeyboardEntryWarningPolicy.meetingKeyDisplay(in: modifierMeetingOnly), "modifier-only meeting binding is not blocked")

        assertTrue(
            SecureKeyboardEntryWarningPolicy.shouldPoll(
                dictationUsesModifierKey: true,
                dictationShortcutsEnabled: false,
                meetingShortcutBlocked: true
            ),
            "blocked meeting shortcut polls even when dictation is off"
        )

        let (meetingShown, meetingOnly) = decide(
            snapshot: obsidian,
            dictationModifier: true,
            dictationEnabled: false,
            meetingKey: meetingDisplay,
            now: 100
        )
        assertEqual(
            shownText(meetingOnly),
            "Shortcuts are blocked until Obsidian releases Secure Keyboard Entry. ⌥M meeting won't work."
        )

        let (_, rebound) = decide(
            previous: meetingShown,
            snapshot: obsidian,
            dictationModifier: true,
            dictationEnabled: false,
            meetingKey: "⌃F9",
            now: 101
        )
        assertTrue(shownText(rebound)?.contains("⌃F9 meeting") == true, "rebinding updates notice copy")
        assertNil(rebound.log, "same owner rebind does not re-log")

        let (_, both) = decide(snapshot: obsidian, dictationModifier: false, dictationKey: "F8", meetingKey: "⌥M", now: 100)
        assertEqual(
            shownText(both),
            "Shortcuts are blocked until Obsidian releases Secure Keyboard Entry. F8 dictation and ⌥M meeting won't work."
        )
    }

    runSuite("SecureKeyboardEntryWarningPolicy — parses console-user PIDs, resolves names, and bounds poll interval") {
        let users: [[String: Any]] = [
            [
                SecureEventInputRegistryKeys.onConsole: false,
                SecureEventInputRegistryKeys.secureInputPID: 111,
            ],
            [
                SecureEventInputRegistryKeys.onConsole: true,
                SecureEventInputRegistryKeys.secureInputPID: 0,
            ],
            [
                SecureEventInputRegistryKeys.onConsole: NSNumber(value: true),
                SecureEventInputRegistryKeys.secureInputPID: NSNumber(value: 4242),
            ],
        ]
        assertEqual(
            SecureKeyboardEntryWarningPolicy.ownerProcessID(fromConsoleUsers: users),
            4242,
            "must skip off-console sessions and non-positive PIDs"
        )
        assertEqual(
            SecureKeyboardEntryWarningPolicy.resolveOwnerDisplayName(runningApplicationName: "  1Password ", processName: "1password-helper"),
            "1Password"
        )
        assertEqual(
            SecureKeyboardEntryWarningPolicy.resolveOwnerDisplayName(runningApplicationName: "   ", processName: "loginwindow"),
            "loginwindow"
        )
        let ns = SecureKeyboardEntryWarningPolicy.pollIntervalNanoseconds
        assertTrue(ns >= 2_000_000_000 && ns <= 3_000_000_000, "poll interval stays in the 2-3 s window")
    }
}
