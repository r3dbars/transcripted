// MeetingLanguageMenu.swift
// The languages Home's Transcribe again in… submenu offers for one saved
// meeting (never the Settings default). Plain data so the fast tests can
// check it.

import Foundation

enum MeetingLanguageMenu {
    struct Item: Equatable {
        /// "auto" or a language code, as `TranscriptionLanguageSelection(rawValue:)` reads it.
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
}
