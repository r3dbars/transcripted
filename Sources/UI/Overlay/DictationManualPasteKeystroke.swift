// DictationManualPasteKeystroke.swift
// Whether a key press is the person's own ⌘V, so a "Not pasted" notice can
// step aside once they paste the words themselves.

import AppKit

enum DictationManualPasteKeystroke {
    /// The V key's position, whatever the keyboard layout prints on it.
    static let vKeyCode: UInt16 = 9

    /// Caps Lock, the keypad and fn don't change what ⌘V means, so only
    /// Shift, Control and Option rule a press out. The key counts by its
    /// character ("v" on any Latin layout), or by the V key's position when
    /// the layout types no Latin letter there (Cyrillic and the like).
    static func isPaste(modifierFlags: NSEvent.ModifierFlags, keyCode: UInt16, charactersIgnoringModifiers: String?) -> Bool {
        let flags = modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        guard flags == .command else { return false }
        let character = charactersIgnoringModifiers?.lowercased() ?? ""
        if character == "v" { return true }
        return keyCode == vKeyCode && !character.unicodeScalars.contains { $0.isASCII && $0.properties.isAlphabetic }
    }
}
