// SpeakerPeoplePrintSections.swift
// The saved people in Settings › Speakers as one plain list, in the order the
// view model gives them (named people first, those needing a look and then
// those in the most meetings leading; unnamed voices after, minus the open
// review card's while it's drawn; `SpeakerPeopleQuietList.namedFirst`).
// No section headers: what a person's
// row says about them (meetings, "same as Mark?", "still learning") comes
// from SpeakerPeopleQuietList (Foundation-pure, tested); each row is
// SpeakerPersonRow.

import SwiftUI
import TranscriptedCore

struct SpeakerPrintSectionsView: View {
    /// Already searched and sorted (`SpeakerPeopleSettingsViewModel.directoryProfiles`).
    let profiles: [SpeakerProfile]
    @ObservedObject var model: SpeakerPeopleSettingsViewModel
    @Binding var expandedPersonID: UUID?

    var body: some View {
        // A plain stack, no LazyVStack: every row is laid out once, so the
        // list's height is exact from the start. Each lazy layout tried here
        // moved the scroll under the reader on macOS 26.6: a LazyVStack per
        // section hung it mid-scroll (and jumped back on macOS 27), and one
        // LazyVStack still jumped back about 1,400 pt now and then while it
        // placed rows (scripts/dev/test-speakers-directory-scroll.sh).
        VStack(alignment: .leading, spacing: 2) {
            ForEach(profiles, id: \.id) { profile in
                SpeakerPersonRow(profile: profile, model: model, expandedPersonID: $expandedPersonID)
            }
        }
        .accessibilityElement(children: .contain)
    }
}
