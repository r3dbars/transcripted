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
    }

    /// Auto-detect first, then every language, in catalog order. A model that
    /// can't be told a language (Parakeet) gets Auto-detect alone, which is
    /// still how a meeting saved with a forced language goes back to Auto.
    static func items(explicitLanguages: Bool) -> [Item] {
        let auto = Item(code: TranscriptionLanguagePreferences.automaticValue, title: "Auto-detect")
        guard explicitLanguages else { return [auto] }
        return [auto] + TranscriptionLanguagePreferences.supportedLanguages.map { Item(code: $0.code, title: $0.title) }
    }
}
