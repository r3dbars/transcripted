// DictationAutoSendPreferencesTests.swift
// Per-app Auto Enter ("Press send after pasting") defaults, bundle ID
// normalization, enable/disable persistence, request gating, and paste-outcome
// eligibility.

import Foundation

func testDictationAutoSendPreferences() {
    runSuite("Auto Enter needs the same confirmed field even when the app stays frontmost") {
        func matches(_ field: String?, pid: pid_t = 11) -> Bool {
            DictationAutoSendPolicy.sameDestination(
                targetPID: 11, focusedPID: pid, confirmedField: "composer" as NSString,
                focusedField: field.map { $0 as NSString }
            )
        }
        assertTrue(matches("composer"))
        assertFalse(matches("other conversation"))
        assertFalse(matches(nil))
        assertFalse(matches("composer", pid: 12))
        assertFalse(DictationAutoSendPolicy.sameDestination(
            targetPID: 11, focusedPID: 11, confirmedField: nil, focusedField: "composer" as NSString
        ))
    }

    runSuite("DictationAutoSendPreferences — defaults, enable/disable, send key, and bundle ID normalization") {
        let (defaults, suiteName) = makeAutoSendDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        assertFalse(DictationAutoSendPreferences.isEnabled(userDefaults: defaults), "auto enter should default off")
        assertEqual(DictationAutoSendPreferences.sendKey(userDefaults: defaults), .enter, "send key should default to Enter")
        assertEqual(DictationAutoSendPreferences.allowedBundleIDs(userDefaults: defaults), [], "allowed apps should default empty")

        DictationAutoSendPreferences.setEnabled(true, userDefaults: defaults)
        DictationAutoSendPreferences.setSendKey(.commandEnter, userDefaults: defaults)
        DictationAutoSendPreferences.setAllowedBundleIDs(
            ["  com.example.Chat \n", "", "   ", "com.example.Notes", "com.example.Chat"],
            userDefaults: defaults
        )

        assertTrue(DictationAutoSendPreferences.isEnabled(userDefaults: defaults))
        assertEqual(DictationAutoSendPreferences.sendKey(userDefaults: defaults), .commandEnter)
        assertEqual(
            DictationAutoSendPreferences.allowedBundleIDs(userDefaults: defaults),
            ["com.example.Chat", "com.example.Notes"],
            "allowed bundle IDs should trim whitespace and drop empty entries"
        )

        DictationAutoSendPreferences.setEnabled(false, userDefaults: defaults)
        assertFalse(DictationAutoSendPreferences.isEnabled(userDefaults: defaults), "explicit disable should persist")

        defaults.set("unknown_key", forKey: "dictationAutoEnterKey")
        assertEqual(DictationAutoSendPreferences.sendKey(userDefaults: defaults), .enter, "unknown raw send key falls back to Enter")
    }

    runSuite("DictationAutoSendPolicy — gates Auto Enter on feature toggle, text, duration, and allowed app") {
        let minDuration = TranscriptedConstants.dictationAutoEnterMinimumDuration
        let allowed: Set<String> = ["com.example.Chat"]

        let ready = DictationAutoSendPolicy.requestDecision(
            isEnabled: true,
            key: .commandEnter,
            text: "Ship it",
            duration: minDuration,
            sourceBundleID: "com.example.Chat",
            allowedBundleIDs: allowed
        )
        assertEqual(ready, DictationAutoSendRequestDecision(expected: true, key: .commandEnter, blockReason: .none))
        assertFalse(ready.pasteMayEndWaitOnLikelyPaste, "expected Auto Enter keeps the full confirmation wait")

        let featureOff = DictationAutoSendPolicy.requestDecision(
            isEnabled: false, key: .enter, text: "Ship it", duration: minDuration,
            sourceBundleID: "com.example.Chat", allowedBundleIDs: allowed
        )
        assertEqual(featureOff.blockReason, .featureOff)
        assertFalse(featureOff.expected)
        assertTrue(featureOff.pasteMayEndWaitOnLikelyPaste)

        let emptyText = DictationAutoSendPolicy.requestDecision(
            isEnabled: true, key: .enter, text: "  \n\t ", duration: minDuration,
            sourceBundleID: "com.example.Chat", allowedBundleIDs: allowed
        )
        assertEqual(emptyText.blockReason, .emptyText)

        let tooShort = DictationAutoSendPolicy.requestDecision(
            isEnabled: true, key: .enter, text: "Tap", duration: minDuration - 0.01,
            sourceBundleID: "com.example.Chat", allowedBundleIDs: allowed
        )
        assertEqual(tooShort.blockReason, .durationTooShort)

        let unknownApp = DictationAutoSendPolicy.requestDecision(
            isEnabled: true, key: .enter, text: "Ship it", duration: minDuration,
            sourceBundleID: nil, allowedBundleIDs: allowed
        )
        assertEqual(unknownApp.blockReason, .sourceAppUnknown)

        let disallowedApp = DictationAutoSendPolicy.requestDecision(
            isEnabled: true, key: .enter, text: "Ship it", duration: minDuration,
            sourceBundleID: "com.example.Notes", allowedBundleIDs: allowed
        )
        assertEqual(disallowedApp.blockReason, .appNotAllowed)
    }

    runSuite("DictationAutoSendOutcome and TextPasteOutcome — only confirmed paste allows Auto Enter") {
        assertTrue(TextPasteOutcome.pasted.allowsAutoSend)
        assertNil(TextPasteOutcome.pasted.autoSendBlockReason)

        assertFalse(TextPasteOutcome.likelyPasted.allowsAutoSend, "unattributed clipboard read must never authorize Auto Enter")
        assertEqual(TextPasteOutcome.likelyPasted.autoSendBlockReason, .pasteUnverified)

        assertFalse(TextPasteOutcome.copied("not confirmed", reason: .pasteNotConfirmed).allowsAutoSend)
        assertEqual(TextPasteOutcome.copied("not confirmed", reason: .pasteNotConfirmed).autoSendBlockReason, .pasteNotConfirmed)
        assertEqual(TextPasteOutcome.copied("focus moved", reason: .focusChanged).autoSendBlockReason, .targetChanged)
        assertEqual(TextPasteOutcome.copied("ax off", reason: .accessibilityMissing).autoSendBlockReason, .accessibilityMissing)
        assertEqual(TextPasteOutcome.copied("event failed", reason: .pasteEventCreationFailed).autoSendBlockReason, .eventCreationFailed)
        assertEqual(TextPasteOutcome.failed("failed", reason: .temporaryClipboardWriteFailed).autoSendBlockReason, .pasteFailed)

        assertEqual(DictationAutoSendOutcome.sent(.enter).confirmationTitle, "Pasted + Enter")
        assertEqual(DictationAutoSendOutcome.sent(.commandEnter).confirmationTitle, "Pasted + Cmd + Enter")
        assertNil(DictationAutoSendOutcome.disabled.confirmationTitle)
        assertNil(DictationAutoSendOutcome.failed(.targetChanged).confirmationTitle)

        for failure in [DictationAutoSendFailure.accessibilityMissing, .targetChanged, .eventCreationFailed] {
            assertTrue(failure.message.hasPrefix("Pasted, but"), "failure copy should lead with the text having pasted")
            assertTrue(failure.message.contains("send"), "failure copy should match Settings wording")
            assertFalse(failure.message.contains("Auto Enter"))
            assertFalse(failure.message.contains("Return"))
        }

        let expected = DictationAutoSendRequestDecision(expected: true, key: .enter, blockReason: .none)
        let telemetry = DictationAutoSendTelemetry.snapshot(
            request: expected,
            pasteOutcome: .likelyPasted,
            sendOutcome: .disabled
        )
        assertEqual(
            telemetry.analyticsProperties,
            [
                "auto_send_expected": "true",
                "auto_send_key": "enter",
                "auto_send_block_reason": "paste_unverified",
            ]
        )
    }
}

private func makeAutoSendDefaults() -> (UserDefaults, String) {
    let suiteName = "DictationAutoSendPreferencesTests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defaults.removePersistentDomain(forName: suiteName)
    return (defaults, suiteName)
}
