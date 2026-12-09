import Foundation

func testMeetingLowSpeechPreferences() {
    runSuite("Skipping meetings with no real talk is off until the user turns it on") {
        let (defaults, suiteName) = makeLowSpeechDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        assertFalse(MeetingLowSpeechPreferences.isEnabled(userDefaults: defaults), "off by default")
        assertTrue(
            MeetingLowSpeechPreferences.activeMinimumSeconds(userDefaults: defaults) == nil,
            "while off, a meeting is never given a minimum, so every meeting is kept"
        )
    }

    runSuite("With the switch on a meeting needs 30 s of speech unless another amount was picked") {
        let (defaults, suiteName) = makeLowSpeechDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        MeetingLowSpeechPreferences.setEnabled(true, userDefaults: defaults)
        assertEqual(MeetingLowSpeechPreferences.activeMinimumSeconds(userDefaults: defaults), 30, "default amount")

        MeetingLowSpeechPreferences.setMinimumSeconds(15, userDefaults: defaults)
        assertEqual(MeetingLowSpeechPreferences.activeMinimumSeconds(userDefaults: defaults), 15, "15 s pick")
        MeetingLowSpeechPreferences.setMinimumSeconds(60, userDefaults: defaults)
        assertEqual(MeetingLowSpeechPreferences.activeMinimumSeconds(userDefaults: defaults), 60, "60 s pick")

        MeetingLowSpeechPreferences.setEnabled(false, userDefaults: defaults)
        assertTrue(
            MeetingLowSpeechPreferences.activeMinimumSeconds(userDefaults: defaults) == nil,
            "turning it off again keeps the pick but stops skipping"
        )
        assertEqual(MeetingLowSpeechPreferences.minimumSeconds(userDefaults: defaults), 60, "pick is remembered")
    }

    runSuite("A saved amount that isn't one of the choices reads as 30 s") {
        let (defaults, suiteName) = makeLowSpeechDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(7, forKey: MeetingLowSpeechPreferences.minimumSecondsKey)
        assertEqual(MeetingLowSpeechPreferences.minimumSeconds(userDefaults: defaults), 30, "stale value")
        MeetingLowSpeechPreferences.setMinimumSeconds(1_000, userDefaults: defaults)
        assertEqual(MeetingLowSpeechPreferences.minimumSeconds(userDefaults: defaults), 30, "unoffered value is not stored")
    }

    runSuite("The skipped notice reads \"Skipped — under 30 s of talk\" with the chosen amount") {
        assertEqual(MeetingLowSpeechPreferences.skippedNotice(seconds: 30), "Skipped — under 30 s of talk", "notice")
        assertEqual(MeetingLowSpeechPreferences.skippedTitle, "Skipped", "wing title")
        assertEqual(MeetingLowSpeechPreferences.skippedDetail(seconds: 60), "Under 60 s of talk", "wing detail")
        assertEqual(
            MeetingLowSpeechPreferences.toggleSubtitle(seconds: 30),
            "Recordings with under 30 seconds of speech aren't saved.",
            "settings subtitle"
        )
    }
}

private func makeLowSpeechDefaults() -> (UserDefaults, String) {
    let suiteName = "MeetingLowSpeechPreferencesTests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defaults.removePersistentDomain(forName: suiteName)
    return (defaults, suiteName)
}
