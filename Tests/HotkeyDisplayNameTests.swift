import Carbon
import Foundation

func testHotkeyDisplayName() {
    let functionKeys: [(code: UInt32, title: String)] = [
        (UInt32(kVK_F13), "F13"), (UInt32(kVK_F14), "F14"),
        (UInt32(kVK_F15), "F15"), (UInt32(kVK_F16), "F16"),
        (UInt32(kVK_F17), "F17"), (UInt32(kVK_F18), "F18"),
        (UInt32(kVK_F19), "F19"), (UInt32(kVK_F20), "F20"),
    ]
    let navigationKeys: [(code: UInt32, title: String)] = [
        (UInt32(kVK_Home), "Home"), (UInt32(kVK_End), "End"),
        (UInt32(kVK_PageUp), "Page Up"), (UInt32(kVK_PageDown), "Page Down"),
    ]

    runSuite("Shortcut labels name what the key types in the keyboard layout, not its US position") {
        func layout(_ id: String) -> TISInputSource? {
            let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
            return (TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource])?.first
        }
        guard let french = layout("com.apple.keylayout.French"), let us = layout("com.apple.keylayout.US") else {
            assertTrue(false, "macOS always ships the French and US layouts")
            return
        }
        func label(_ keyCode: Int, in source: TISInputSource) -> String? {
            KeyboardLayoutKeyLabels.typedCharacters(for: UInt32(keyCode), in: source)
                .flatMap(KeyboardLayoutKeyLabels.label(forTyped:))
        }
        assertEqual(label(kVK_ANSI_M, in: french), Optional(","), "AZERTY types , where US has M")
        assertEqual(label(kVK_ANSI_Semicolon, in: french), Optional("M"), "AZERTY's M sits at the US ; key")
        assertEqual(label(kVK_ANSI_A, in: french), Optional("Q"))
        assertEqual(label(kVK_ANSI_M, in: us), Optional("M"), "US labels stay as they were")

        let meeting = PhysicalDictationTriggerPreferences.defaultMeetingBinding
        assertEqual(
            PhysicalDictationTriggerPreferences.displayString(for: meeting) { label(Int($0), in: french) },
            "⌥,",
            "the default Meetings key reads Option-comma on AZERTY"
        )
        assertEqual(
            PhysicalDictationTriggerPreferences.displayString(for: meeting) { _ in nil },
            "⌥M",
            "with no layout label it keeps the fixed name"
        )
    }

    runSuite("With the host layout turned off, shortcut labels keep their fixed US names") {
        let saved = KeyboardLayoutKeyLabels.followsCurrentLayout
        defer { KeyboardLayoutKeyLabels.followsCurrentLayout = saved }
        KeyboardLayoutKeyLabels.followsCurrentLayout = false
        assertNil(KeyboardLayoutKeyLabels.currentLabel(for: UInt32(kVK_ANSI_M)), "no lookup of the Mac's layout")
        assertEqual(
            PhysicalDictationTriggerPreferences.displayString(for: PhysicalDictationTriggerPreferences.defaultMeetingBinding),
            "⌥M"
        )
    }

    runSuite("Layout labels keep fixed names for keys that read the same everywhere or can't be shown") {
        assertFalse(KeyboardLayoutKeyLabels.isLayoutDependent(UInt32(kVK_ANSI_1)), "digits keep their keycap number")
        assertFalse(KeyboardLayoutKeyLabels.isLayoutDependent(UInt32(kVK_F8)))
        assertFalse(KeyboardLayoutKeyLabels.isLayoutDependent(UInt32(kVK_RightOption)))
        assertTrue(KeyboardLayoutKeyLabels.isLayoutDependent(UInt32(kVK_ANSI_M)))
        assertNil(KeyboardLayoutKeyLabels.currentLabel(for: UInt32(kVK_F8)))

        assertEqual(KeyboardLayoutKeyLabels.label(forTyped: "q"), Optional("Q"))
        assertEqual(KeyboardLayoutKeyLabels.label(forTyped: "ü"), Optional("Ü"), "Latin letters with accents are fine")
        assertNil(KeyboardLayoutKeyLabels.label(forTyped: "ь"), "a Cyrillic layout keeps the Latin keycap letter")
        assertNil(KeyboardLayoutKeyLabels.label(forTyped: ""))
        assertNil(KeyboardLayoutKeyLabels.label(forTyped: " "))
        assertNil(KeyboardLayoutKeyLabels.label(forTyped: "\u{10}"))
        assertNil(KeyboardLayoutKeyLabels.label(forTyped: "ab"))
    }

    runSuite("Extended function keys have readable names in both shortcut display paths") {
        for key in functionKeys {
            assertEqual(HotkeyPreferences.keyName(for: key.code), key.title)
            assertEqual(HotkeyPreferences.displayString(for: HotkeyBinding(keyCode: key.code, modifiers: 0)),
                        key.title)
            assertEqual(PhysicalDictationTriggerPreferences.displayString(for:
                PhysicalDictationTriggerBinding(keyCode: key.code)), key.title,
                "Settings uses the physical-binding display path")
        }
    }

    runSuite("Control navigation shortcuts show key names rather than numeric fallback labels") {
        for key in navigationKeys {
            assertEqual(HotkeyPreferences.keyName(for: key.code), key.title)
            assertEqual(HotkeyPreferences.displayString(for:
                HotkeyBinding(keyCode: key.code, modifiers: UInt32(controlKey))), "⌃" + key.title)
            assertEqual(PhysicalDictationTriggerPreferences.displayString(for:
                PhysicalDictationTriggerBinding(keyCode: key.code, modifiers: PhysicalDictationTriggerModifiers.control)),
                "⌃" + key.title)
        }
    }

    runSuite("Duplicate shortcut messages identify extended and navigation bindings by readable name") {
        let function = PhysicalDictationTriggerBinding(keyCode: UInt32(kVK_F20))
        assertEqual(PhysicalDictationTriggerPreferences.duplicateReason(
            for: function, otherShortcuts: [(name: "Meetings", binding: function)]
        ), "F20 is already used for Meetings. Choose a different key.")
        let navigation = PhysicalDictationTriggerBinding(keyCode: UInt32(kVK_Home),
                                                        modifiers: PhysicalDictationTriggerModifiers.control)
        assertEqual(PhysicalDictationTriggerPreferences.duplicateReason(
            for: navigation, otherShortcuts: [(name: "Dictation key", binding: navigation)]
        ), "⌃Home is already used for Dictation key. Choose a different key.")
    }

    runSuite("Tab, Help and ISO/JIS keys show names, not raw key codes") {
        let named: [(code: Int, title: String)] = [
            (kVK_Tab, "Tab"), (kVK_Help, "Help"), (kVK_Escape, "Esc"),
            (kVK_ISO_Section, "§"), (kVK_JIS_Yen, "¥"), (kVK_JIS_Underscore, "_"),
            (kVK_JIS_KeypadComma, "Keypad ,"), (kVK_JIS_Eisu, "英数"), (kVK_JIS_Kana, "かな"),
        ]
        for key in named {
            assertEqual(HotkeyPreferences.keyName(for: UInt32(key.code)), key.title)
        }
        assertEqual(
            PhysicalDictationTriggerPreferences.displayString(for:
                PhysicalDictationTriggerBinding(keyCode: UInt32(kVK_Tab), modifiers: PhysicalDictationTriggerModifiers.control)),
            "⌃Tab",
            "a recorded Control-Tab reads ⌃Tab, not ⌃Key48"
        )
    }

    runSuite("F-keys and arrows leave out the Fn macOS adds on its own; real Fn chords keep it") {
        let function = PhysicalDictationTriggerModifiers.function
        let control = PhysicalDictationTriggerModifiers.control
        func display(_ keyCode: Int, _ modifiers: UInt32) -> String {
            PhysicalDictationTriggerPreferences.displayString(for:
                PhysicalDictationTriggerBinding(keyCode: UInt32(keyCode), modifiers: modifiers)) { _ in nil }
        }
        assertEqual(display(kVK_F8, function), "F8", "a recorded F8 doesn't ask the user to hold Fn")
        assertEqual(display(kVK_F8, function | control), "⌃F8")
        assertEqual(display(kVK_LeftArrow, function | control), "⌃←", "arrows always carry Fn from macOS")
        assertEqual(display(kVK_Home, function | control), "⌃Home")
        assertEqual(display(kVK_Space, function), "Fn Space", "Fn is a real part of a Space chord")
        assertEqual(display(kVK_ANSI_D, function), "Fn D")
    }

    runSuite("Existing shortcut names modifiers and unknown-key fallback remain stable") {
        assertEqual(HotkeyPreferences.keyName(for: UInt32(kVK_F12)), "F12")
        assertEqual(HotkeyPreferences.keyName(for: UInt32(kVK_LeftArrow)), "←")
        assertEqual(PhysicalDictationTriggerPreferences.displayString(for:
            PhysicalDictationTriggerBinding(keyCode: UInt32(kVK_ANSI_D),
                                            modifiers: PhysicalDictationTriggerModifiers.command | PhysicalDictationTriggerModifiers.option)),
            "⌥⌘D")
        assertEqual(HotkeyPreferences.keyName(for: 65_535), "Key65535")
        assertEqual(PhysicalDictationTriggerPreferences.displayString(for:
            PhysicalDictationTriggerBinding(keyCode: 65_535)), "Key65535")
    }
}
