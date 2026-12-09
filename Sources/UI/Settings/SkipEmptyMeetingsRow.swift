// SkipEmptyMeetingsRow.swift
// Settings › Advanced › Meeting recording options: "Skip meetings with no real
// talk", off by default, plus the speech needed to keep a meeting while it's on.
// Both choices live in UserDefaults (`MeetingLowSpeechPreferences`); the next
// meeting that stops reads them, nothing else needs to hear about the change.

import SwiftUI

struct SkipEmptyMeetingsRow: View {
    @AppStorage(MeetingLowSpeechPreferences.enabledKey)
    private var skipEnabled = false
    @AppStorage(MeetingLowSpeechPreferences.minimumSecondsKey)
    private var storedMinimumSeconds = MeetingLowSpeechPreferences.defaultSeconds

    /// Anything outside the offered choices reads as the default, so a stale
    /// or hand-edited value never leaves the picker without a selection.
    private var minimumSeconds: Int {
        MeetingLowSpeechPreferences.choices.contains(storedMinimumSeconds)
            ? storedMinimumSeconds
            : MeetingLowSpeechPreferences.defaultSeconds
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            toggleRow
            if skipEnabled {
                pickerRow
            }
        }
    }

    private var toggleRow: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                GeneralTitleLabel(
                    title: MeetingLowSpeechPreferences.toggleTitle,
                    info: GeneralInfo(
                        title: MeetingLowSpeechPreferences.toggleTitle,
                        message: "Off keeps every meeting. When on, a meeting with less talk than you choose is dropped after you stop: no transcript and no audio are saved, and the island says it was skipped."
                    )
                )
                Text(MeetingLowSpeechPreferences.toggleSubtitle(seconds: minimumSeconds))
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink2)
                    .lineLimit(2)
            }

            Spacer(minLength: 10)

            Toggle(MeetingLowSpeechPreferences.toggleTitle, isOn: $skipEnabled)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.regular)
                .help(MeetingLowSpeechPreferences.toggleSubtitle(seconds: minimumSeconds))
                .accessibilityLabel(Text(MeetingLowSpeechPreferences.toggleTitle))
                .accessibilityValue(Text(skipEnabled ? "On" : "Off"))
                .accessibilityIdentifier("transcripted.settings.advanced.skip-empty-meetings")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 44)
        .overlay(alignment: .bottom) { SettingsRowHairline() }
    }

    private var pickerRow: some View {
        SettingsControlRow(
            title: MeetingLowSpeechPreferences.pickerTitle,
            automationIdentifier: "transcripted.settings.advanced.skip-empty-meetings-minimum"
        ) {
            Picker(MeetingLowSpeechPreferences.pickerTitle, selection: Binding(
                get: { minimumSeconds },
                set: { storedMinimumSeconds = $0 }
            )) {
                ForEach(MeetingLowSpeechPreferences.choices, id: \.self) { seconds in
                    Text(MeetingLowSpeechPreferences.choiceLabel(seconds)).tag(seconds)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
        }
    }
}
