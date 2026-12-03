import SwiftUI

/// The Settings > Speakers page: the title with inline folding search and
/// local-only line, then the "Who spoke?" card and the people Transcripted
/// knows. Extracted from `TranscriptedSettingsView` (codebase audit
/// 2026-07-08 wave 2, spec W2-A).
struct PeopleSettingsPage: View {
    @ObservedObject var speakerPeopleModel: SpeakerPeopleSettingsViewModel
    let onStartMeeting: () -> Void

    private var showsSearch: Bool {
        (!speakerPeopleModel.profiles.isEmpty && speakerPeopleModel.directoryCount > 0)
            || !speakerPeopleModel.searchText.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 8) {
                    Text("Speakers")
                        .font(LibraryTokens.title)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    if showsSearch {
                        SpeakerPeopleHeaderSearchControl(model: speakerPeopleModel)
                    }
                }

                Text(SpeakerPrintDirectory.headerLine)
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink2)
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

            SpeakerPeopleSettingsSection(
                model: speakerPeopleModel,
                onStartMeeting: onStartMeeting
            )

            CallSpeakerNamesToggleRow()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.settings.page.people")
    }
}
