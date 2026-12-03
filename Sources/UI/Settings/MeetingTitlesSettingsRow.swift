// MeetingTitlesSettingsRow.swift
// Settings > Meetings "Titles and summaries" (`MeetingTitlesController`).
// On unless turned off, on Macs with 16 GB of memory or more: the 3.1 GB
// on-device model downloads by itself, then new meetings are labeled and,
// once, the ones already saved.

import SwiftUI

struct MeetingTitlesSettingsRow: View {
    @ObservedObject var controller: MeetingTitlesController = .shared
    var showsDivider = true

    private static let title = "Titles and summaries"

    var body: some View {
        HStack(spacing: 10) {
            GeneralTitleLabel(
                title: Self.title,
                info: GeneralInfo(
                    title: Self.title,
                    message: """
                    After transcription and speaker naming, an on-device model adds a title, takeaway, and summary to the meeting’s Markdown. Your titles and meaningful calendar titles take priority.

                    The 3.1 GB model downloads after your first meeting or when you choose Download now. Automatic downloads wait for a non-hotspot connection, Low Data Mode to be off, and 10 GB of free space after the download.

                    Saved meetings update newest first, while plugged in and idle. This setting starts on Macs with at least 16 GB of memory.
                    """
                )
            )

            Spacer(minLength: 10)

            status

            Toggle(Self.title, isOn: Binding(
                get: { controller.isEnabled },
                set: { controller.setEnabled($0) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.regular)
            .help(MeetingTitlesSettingsCopy.help(isEnabled: controller.isEnabled, status: controller.modelStatus))
            .accessibilityLabel(Text(Self.title))
            .accessibilityValue(Text(controller.isEnabled ? "On" : "Off"))
            .accessibilityIdentifier("transcripted.settings.general.meeting-titles")
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .overlay(alignment: .bottom) {
            if showsDivider {
                SettingsRowHairline()
            }
        }
        .onAppear { controller.resumeWaitingDownload() }
    }

    @ViewBuilder
    private var status: some View {
        switch MeetingTitlesSettingsCopy.state(isEnabled: controller.isEnabled, status: controller.modelStatus, activity: controller.activity) {
        case .caption(let text):
            Text(text)
                .font(LibraryTokens.meta)
                .foregroundStyle(LibraryTokens.ink2)
        case .progress(let fraction, let text):
            HStack(spacing: 8) {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .frame(width: 80)
                Text(text)
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink2)
                    .monospacedDigit()
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("transcripted.settings.general.meeting-titles.progress")
        case .waiting(let text):
            HStack(spacing: 8) {
                Text(text)
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink2)
                SettingsInlineActionButton(title: MeetingTitlesSettingsCopy.downloadNowTitle, symbolName: "arrow.down.circle") {
                    controller.retry()
                }
                .accessibilityIdentifier("transcripted.settings.general.meeting-titles.download-now")
            }
        case .failed(let text):
            HStack(spacing: 8) {
                Text(text)
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.attention)
                SettingsInlineActionButton(title: "Try again", symbolName: "arrow.clockwise") {
                    controller.retry()
                }
                .accessibilityIdentifier("transcripted.settings.general.meeting-titles.retry")
            }
        }
    }
}
