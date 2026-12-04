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

    /// Auto-detect first, then every language the model takes, in catalog order.
    static let items: [Item] =
        [Item(code: TranscriptionLanguagePreferences.automaticValue, title: "Auto-detect")]
        + TranscriptionLanguagePreferences.supportedLanguages.map { Item(code: $0.code, title: $0.title) }
}
