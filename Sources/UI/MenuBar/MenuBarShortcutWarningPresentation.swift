// MenuBarShortcutWarningPresentation.swift
// Foundation-pure copy and action for the menu bar header's shortcut warning,
// so the warning says what to do and clicking it opens the right place.

import Foundation

struct MenuBarShortcutWarningPresentation: Equatable {
    enum Action: Equatable {
        case openAccessibilitySettings
    }

    let text: String
    let action: Action?

    /// `hotkeyError` is the capture engine's single current warning. Known
    /// warnings are matched by equality against the exact strings the engine
    /// produces; any other text still shows, just without an action.
    ///
    /// The macOS Fn key conflict stays out of the menu: shortcuts still work,
    /// and Settings > Shortcuts already explains it with a button to fix it.
    ///
    /// `failedToStartMessage` is the engine's "tap couldn't start though
    /// Accessibility reads as on" error, usually a stale grant after an
    /// update; the fix is the same Accessibility pane.
    static func resolve(
        hotkeyError: String?,
        accessibilityErrorMessage: String,
        failedToStartMessage: String? = nil,
        functionKeyConflictWarning: String?
    ) -> MenuBarShortcutWarningPresentation? {
        guard let hotkeyError, !hotkeyError.isEmpty else { return nil }
        if hotkeyError == accessibilityErrorMessage {
            return MenuBarShortcutWarningPresentation(
                text: "Your keys need Accessibility to work. Click to turn it on.",
                action: .openAccessibilitySettings
            )
        }
        if let failedToStartMessage, hotkeyError == failedToStartMessage {
            return MenuBarShortcutWarningPresentation(
                text: "Your keys couldn't start. Click to turn Accessibility off and on for Transcripted.",
                action: .openAccessibilitySettings
            )
        }
        if let functionKeyConflictWarning, hotkeyError == functionKeyConflictWarning {
            return nil
        }
        return MenuBarShortcutWarningPresentation(text: hotkeyError, action: nil)
    }

    /// Registration warnings occupy the header first. When those are absent,
    /// a Secure Keyboard Entry notice can use the same row. The Fn conflict
    /// is already filtered by `resolve(hotkeyError:...)`, so a nil
    /// `hotkeyWarning` here still lets the secure-input copy through.
    static func resolve(
        hotkeyWarning: MenuBarShortcutWarningPresentation?,
        secureKeyboardEntryNotice: String?
    ) -> MenuBarShortcutWarningPresentation? {
        if let hotkeyWarning { return hotkeyWarning }
        guard let secureKeyboardEntryNotice, !secureKeyboardEntryNotice.isEmpty else {
            return nil
        }
        return MenuBarShortcutWarningPresentation(text: secureKeyboardEntryNotice, action: nil)
    }
}
