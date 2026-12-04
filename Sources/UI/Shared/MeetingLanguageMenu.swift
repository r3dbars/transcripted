// MeetingLanguageMenu.swift
// The language menu for a meeting: the recording island's globe (this
// meeting only, never the Settings default) and Home's Transcribe again in…
// submenu. Plain data so the fast tests can check it.

import Foundation

enum MeetingLanguageMenu {
    struct Item: Equatable {
        /// "auto" or a language code, as `NotchIslandAction.meetingSetLanguage` carries it.
        let code: String
        let title: String
        let isChecked: Bool
        let separatorBefore: Bool
    }

    /// Auto first, then every language the model takes, the current one checked.
    static func items(current: String) -> [Item] {
        let current = TranscriptionLanguagePreferences.normalizedLanguageCode(current)
        let auto = Item(code: TranscriptionLanguagePreferences.automaticValue, title: "Auto-detect",
                        isChecked: current == TranscriptionLanguagePreferences.automaticValue, separatorBefore: false)
        return [auto] + TranscriptionLanguagePreferences.supportedLanguages.enumerated().map { index, language in
            Item(code: language.code, title: language.title, isChecked: language.code == current,
                 separatorBefore: index == 0)
        }
    }

    /// "Meeting language: Auto-detect" / "Meeting language: Spanish".
    static func toolTip(current: String) -> String {
        let code = TranscriptionLanguagePreferences.normalizedLanguageCode(current)
        let name = code == TranscriptionLanguagePreferences.automaticValue
            ? "Auto-detect" : TranscriptionLanguagePreferences.displayName(for: code)
        return "Meeting language: \(name)"
    }
}
