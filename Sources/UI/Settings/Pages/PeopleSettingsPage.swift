import SwiftUI

/// The Settings > Speakers page: the shared page header (title, local-only
/// status line, inline folding search), then the "Who spoke?" card and the
/// people Transcripted knows. Extracted from `TranscriptedSettingsView`
/// (codebase audit 2026-07-08 wave 2, spec W2-A).
struct PeopleSettingsPage: View {
    @ObservedObject var speakerPeopleModel: SpeakerPeopleSettingsViewModel
    let onStartMeeting: () -> Void

    private var showsSearch: Bool {
        (!speakerPeopleModel.profiles.isEmpty && speakerPeopleModel.directoryCount > 0)
            || !speakerPeopleModel.searchText.isEmpty
    }

    var body: some View {
        // The title keeps "Speakers" with the local-only line as its status.
        PageScaffold(
            title: "Speakers",
            status: PageStatus.make(
                count: PageCountLine.people(
                    // Every saved voice, named or not: the "Who spoke?" card
                    // moving on doesn't change who Transcripted knows.
                    speakerPeopleModel.hasLoadedProfiles ? speakerPeopleModel.profiles.count : nil
                ),
                plain: SpeakerPrintDirectory.headerLine
            ),
            search: {
                if showsSearch {
                    SpeakerPeopleHeaderSearchControl(model: speakerPeopleModel)
                }
            }
        ) {
            SpeakerPeopleSettingsSection(
                model: speakerPeopleModel,
                onStartMeeting: onStartMeeting
            )

            CallSpeakerNamesToggleRow()
        }
        .background {
            if showsSearch {
                // ⌘F expands and focuses the inline search while Speakers
                // is showing (before the menu's Find Meetings); ⇧⌘F from
                // anywhere routes through `requestSearchFocus()` too.
                Button("Search speakers") {
                    speakerPeopleModel.requestSearchFocus()
                }
                .keyboardShortcut("f", modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.settings.page.people")
    }
}
