import Foundation

func testDictationCleanupPreferences() {
    runSuite("DictationCleanupPreferences defaults to enabled") {
        let (defaults, suiteName) = makeDictationCleanupDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        assertTrue(DictationCleanupPreferences.isEnabled(userDefaults: defaults), "cleanup should be on by default")
    }

    runSuite("DictationCleanupPreferences persists enabled state") {
        let (defaults, suiteName) = makeDictationCleanupDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        DictationCleanupPreferences.setEnabled(false, userDefaults: defaults)
        assertFalse(DictationCleanupPreferences.isEnabled(userDefaults: defaults), "cleanup should read explicit off state")

        DictationCleanupPreferences.setEnabled(true, userDefaults: defaults)
        assertTrue(DictationCleanupPreferences.isEnabled(userDefaults: defaults), "cleanup should read explicit on state")
    }

    runSuite("Smarter cleanup is off until the user turns it on") {
        let (defaults, suiteName) = makeDictationCleanupDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        assertFalse(DictationCleanupPreferences.isSmartCleanupEnabled(userDefaults: defaults), "smart cleanup should be off by default")
        assertFalse(DictationCleanupPreferences.isSmartCleanupActive(userDefaults: defaults), "smart cleanup should not run by default")

        DictationCleanupPreferences.setSmartCleanupEnabled(true, userDefaults: defaults)
        assertTrue(DictationCleanupPreferences.isSmartCleanupActive(userDefaults: defaults), "smart cleanup should run once turned on")
    }

    runSuite("Smarter cleanup never runs while Clean up pasted text is off") {
        let (defaults, suiteName) = makeDictationCleanupDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        DictationCleanupPreferences.setSmartCleanupEnabled(true, userDefaults: defaults)
        DictationCleanupPreferences.setEnabled(false, userDefaults: defaults)
        assertFalse(DictationCleanupPreferences.isSmartCleanupActive(userDefaults: defaults), "smart cleanup needs the main cleanup switch")
        assertTrue(DictationCleanupPreferences.isSmartCleanupEnabled(userDefaults: defaults), "the smart switch keeps its own state")
    }

    runSuite("DictationCleanupPreferences keeps the storage key stable") {
        assertEqual(
            DictationCleanupPreferences.enabledKey,
            "dictationCleanupEnabled",
            "storage key should not drift across updates"
        )
        assertEqual(
            DictationCleanupPreferences.smartCleanupEnabledKey,
            "dictationSmartCleanupEnabled",
            "smart cleanup storage key should not drift across updates"
        )
    }
}

private func makeDictationCleanupDefaults() -> (UserDefaults, String) {
    let suiteName = "DictationCleanupPreferencesTests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defaults.removePersistentDomain(forName: suiteName)
    return (defaults, suiteName)
}
