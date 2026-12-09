import AppKit

func testDictationManualPasteKeystroke() {
    runSuite("A not-pasted notice recognizes the person's own Command-V") {
        assertTrue(DictationManualPasteKeystroke.isPaste(modifierFlags: .command, keyCode: 9, charactersIgnoringModifiers: "v"))
        assertTrue(
            DictationManualPasteKeystroke.isPaste(modifierFlags: [.command, .capsLock], keyCode: 9, charactersIgnoringModifiers: "V"),
            "Caps Lock doesn't change what Command-V does"
        )
        assertTrue(
            DictationManualPasteKeystroke.isPaste(modifierFlags: .command, keyCode: 9, charactersIgnoringModifiers: "м"),
            "on a Cyrillic layout the V key still pastes"
        )
        assertTrue(
            DictationManualPasteKeystroke.isPaste(modifierFlags: .command, keyCode: 47, charactersIgnoringModifiers: "v"),
            "a layout that moves V (Dvorak) pastes by the letter"
        )
    }

    runSuite("A not-pasted notice ignores keys that aren't a plain paste") {
        assertFalse(
            DictationManualPasteKeystroke.isPaste(modifierFlags: [.command, .shift], keyCode: 9, charactersIgnoringModifiers: "v"),
            "Command-Shift-V is another command"
        )
        assertFalse(
            DictationManualPasteKeystroke.isPaste(modifierFlags: [.command, .option], keyCode: 9, charactersIgnoringModifiers: "v")
        )
        assertFalse(DictationManualPasteKeystroke.isPaste(modifierFlags: [], keyCode: 9, charactersIgnoringModifiers: "v"),
                    "typing v isn't a paste")
        assertFalse(DictationManualPasteKeystroke.isPaste(modifierFlags: .command, keyCode: 8, charactersIgnoringModifiers: "c"))
        assertFalse(
            DictationManualPasteKeystroke.isPaste(modifierFlags: .command, keyCode: 9, charactersIgnoringModifiers: "k"),
            "on a Latin layout that puts another letter on that key, it's that letter's command"
        )
    }
}
