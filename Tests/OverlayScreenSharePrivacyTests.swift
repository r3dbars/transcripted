// OverlayScreenSharePrivacyTests.swift
// Guards that the notch island, the paste-last notice and the dictionary prompt
// stay out of screen sharing, recordings and screenshots (sharingType .none)
// unless the person turns on Show island in screen sharing.

import AppKit
import Foundation

@MainActor
func testOverlayScreenSharePrivacy() async {
    _ = NSApplication.shared

    runSuite("NotchIslandPanel is excluded from screen capture and never takes focus") {
        // Same arguments NotchIslandController.ensurePanel() uses.
        let panel = NotchIslandPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 32),
            styleMask: [],
            backing: .buffered,
            defer: true
        )
        assertEqual(
            panel.sharingType,
            .none,
            "the notch island shows live dictation, the call prompt and meeting status, and must not be visible to screen sharing / capture"
        )
        assertFalse(panel.canBecomeKey, "clicking the island must not pull focus from the app being dictated into")
        assertFalse(panel.canBecomeMain, "the island is never a main window")
        assertEqual(panel.level, .statusBar, "the island sits in the menu bar, above it, below open menus")
        assertTrue(panel.collectionBehavior.contains(.transient), "Mission Control can hide the island during the transition")
        assertFalse(panel.collectionBehavior.contains(.stationary), "the island must not stay above Mission Control")
        assertTrue(
            panel.collectionBehavior.contains([.canJoinAllSpaces, .fullScreenAuxiliary]),
            "the recording island remains eligible to appear in full-screen spaces"
        )
        assertEqual(panel.tabbingMode, .disallowed, "window tabbing would register AppKit's Sidecar device cache")
        let suiteName = "OverlayScreenSharePrivacyTests.island.\(UUID().uuidString)"
        if let defaults = UserDefaults(suiteName: suiteName) {
            defer { defaults.removePersistentDomain(forName: suiteName) }
            panel.applyScreenSharingPreference(userDefaults: defaults)
            assertEqual(panel.sharingType, .none, "the island stays out of screen sharing by default")
            NotchIslandPreferences.setVisibleInScreenSharing(true, userDefaults: defaults)
            panel.applyScreenSharingPreference(userDefaults: defaults)
            assertEqual(panel.sharingType, .readOnly, "the island becomes capturable once the person turns on Show island in screen sharing")
            NotchIslandPreferences.setVisibleInScreenSharing(false, userDefaults: defaults)
            panel.applyScreenSharingPreference(userDefaults: defaults)
            assertEqual(panel.sharingType, .none, "turning the setting off hides the island again")

            // An island already on screen follows the switch without a re-render.
            let observer = panel.observeScreenSharingPreference(userDefaults: defaults)
            defer { NotificationCenter.default.removeObserver(observer) }
            NotchIslandPreferences.setVisibleInScreenSharing(true, userDefaults: defaults)
            assertEqual(panel.sharingType, .readOnly, "turning the switch on shows the island on screen to sharing at once")
            NotchIslandPreferences.setVisibleInScreenSharing(false, userDefaults: defaults)
            assertEqual(panel.sharingType, .none, "turning the switch off hides the island on screen from sharing at once")
        } else {
            assertTrue(false, "expected a scratch UserDefaults suite")
        }
        let offscreen = NSRect(x: 0, y: 5000, width: 360, height: 32)
        assertEqual(
            panel.constrainFrameRect(offscreen, to: nil),
            offscreen,
            "AppKit must not push the island out of the menu bar"
        )
    }

    runSuite("the paste-last-dictation notice panel is excluded from screen capture") {
        let panel = PasteLastDictationFeedbackPresenter().makePanel()
        assertEqual(
            panel.sharingType,
            .none,
            "the paste-last-dictation notice shows dictated text and must not be visible to screen sharing / capture"
        )
        assertFalse(panel.canBecomeKey, "the notice never takes focus")
    }

    runSuite("the dictionary request prompt is excluded from screen capture") {
        let panel = DictionaryRequestCenter().makePanel()
        assertEqual(panel.sharingType, .none, "the prompt lists dictionary words, which can be private names")
        assertFalse(panel.canBecomeKey, "the prompt never takes focus")
    }
}
