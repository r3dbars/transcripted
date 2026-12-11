// TranscriptedMenuCommands.swift
// macOS menu-bar commands that surface Transcripted's top daily actions with
// conventional ⌘-based shortcuts.
//
// This is purely additive: every action routes through an existing app-delegate
// entry point, and none of the user's recordable dictation / meeting triggers
// (dictation, meeting) are remapped. The commands
// only fire while the app is active (a window is open), which is exactly when
// navigation, search, and in-app capture make sense; the global physical
// triggers remain the background path.

import SwiftUI

struct TranscriptedMenuCommands: Commands {
    let appDelegate: TranscriptedAppDelegate

    var body: some Commands {
        // Replace SwiftUI's native Settings action declaratively. A previous
        // one-shot AppKit menu mutation could miss menu construction and leave
        // the empty fallback scene on screen when the user pressed Command-,.
        CommandGroup(replacing: .appSettings) {
            button(for: TranscriptedMenuCommandCatalog.settings)
        }

        // Capture — the two recording actions plus file import.
        CommandMenu("Capture") {
            items(TranscriptedMenuCommandCatalog.capture)
        }

        // Go — jump straight to a sidebar section (opening the window if needed).
        CommandMenu("Go") {
            items(TranscriptedMenuCommandCatalog.go)
        }
    }

    private func items(_ items: [TranscriptedMenuCommandCatalog.Item]) -> some View {
        ForEach(items) { item in
            if item.startsGroup {
                Divider()
            }
            button(for: item)
        }
    }

    private func button(for item: TranscriptedMenuCommandCatalog.Item) -> some View {
        Button(item.title) {
            perform(item.action)
        }
        .keyboardShortcut(
            KeyEquivalent(item.key),
            modifiers: item.usesShift ? [.command, .shift] : .command
        )
    }

    private func perform(_ action: TranscriptedMenuCommandCatalog.Action) {
        TranscriptedMenuCommandCatalog.perform(action, on: appDelegate)
    }
}

extension TranscriptedMenuCommandCatalog {
    /// The navigation source the app-menu Settings item (⌘, and the Settings
    /// scene's fallback button) reports.
    static let appMenuSource = "app_menu"
    /// The navigation source every other menu command reports.
    static let menuCommandSource = "menu_command"

    /// Routes one menu action to the app delegate. ⌘, closes the menu bar
    /// popover first, then opens the real Settings window on General; it never
    /// shows SwiftUI's own Settings scene.
    @MainActor
    static func perform(_ action: Action, on host: TranscriptedAppDelegate) {
        switch action {
        case .openSettings:
            host.closePopover()
            host.showSettingsWindow(page: .general, source: appMenuSource)
        case .startDictation:
            host.startDictationFromSettings()
        case .toggleMeetingRecording:
            host.toggleMeetingRecordingFromMenu()
        case .importAudio:
            host.importAudioFileFromSettings()
        case let .openPage(page):
            host.showSettingsWindow(page: page, source: menuCommandSource)
        case .findCaptures:
            host.focusHomeFindFromMenu(source: menuCommandSource)
        case .findSpeaker:
            host.focusSpeakerSearchFromMenu(source: menuCommandSource)
        }
    }
}
