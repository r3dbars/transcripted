import Foundation

func testLiveMeetingSharingPreferences() {
    runSuite("Live meeting display and agent access have separate consent") {
        let suite = "test.live-meeting-sharing.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            assertTrue(false, "expected isolated preferences")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        typealias Preferences = NotchIslandPreferences

        assertFalse(Preferences.showsLiveTranscript(userDefaults: defaults))
        assertFalse(Preferences.sharesLiveTranscript(userDefaults: defaults))
        Preferences.setSharesLiveTranscript(true, userDefaults: defaults)
        assertNil(defaults.object(forKey: Preferences.sharesLiveTranscriptKey), "sharing requires captions")

        defaults.set(true, forKey: "notchIslandShowsLiveTranscript")
        assertTrue(Preferences.showsLiveTranscript(userDefaults: defaults), "preserve the existing display switch")
        assertFalse(Preferences.sharesLiveTranscript(userDefaults: defaults), "an upgrade must never opt in")
        let legacyGrant = UUID()
        defaults.set(legacyGrant.uuidString, forKey: "shareLiveMeetingTranscriptWithAgents")
        assertEqual(Preferences.liveTranscriptSharingID(userDefaults: defaults), legacyGrant)
        Preferences.setSharesLiveTranscript(false, userDefaults: defaults)
        assertNil(defaults.object(forKey: "shareLiveMeetingTranscriptWithAgents"))
        assertFalse(Preferences.sharesLiveTranscript(userDefaults: defaults))
        defaults.set("invalid", forKey: Preferences.sharesLiveTranscriptKey)
        assertFalse(Preferences.sharesLiveTranscript(userDefaults: defaults))

        Preferences.setSharesLiveTranscript(true, userDefaults: defaults)
        let first = Preferences.liveTranscriptSharingID(userDefaults: defaults)
        assertNotNil(first)
        Preferences.setSharesLiveTranscript(true, userDefaults: defaults)
        assertEqual(Preferences.liveTranscriptSharingID(userDefaults: defaults), first)

        Preferences.setSharesLiveTranscript(false, userDefaults: defaults)
        assertNil(Preferences.liveTranscriptSharingID(userDefaults: defaults))
        assertTrue(Preferences.showsLiveTranscript(userDefaults: defaults), "local captions can continue")
        Preferences.setSharesLiveTranscript(true, userDefaults: defaults)
        assertTrue(Preferences.sharesLiveTranscript(userDefaults: defaults))
        assertTrue(Preferences.liveTranscriptSharingID(userDefaults: defaults) != first, "old files stay revoked")

        Preferences.setShowsLiveTranscript(false, userDefaults: defaults)
        assertNil(defaults.object(forKey: Preferences.sharesLiveTranscriptKey))
        defaults.set(first?.uuidString, forKey: Preferences.sharesLiveTranscriptKey)
        assertFalse(Preferences.sharesLiveTranscript(userDefaults: defaults), "a stale opt-in needs captions")
        Preferences.setShowsLiveTranscript(true, userDefaults: defaults)
        assertFalse(Preferences.sharesLiveTranscript(userDefaults: defaults), "display alone never restores sharing")
    }
}
