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
                    message: "After a meeting is transcribed and its speakers are named, a small model on this Mac names it and writes a one-line takeaway and a short summary into the meeting's Markdown, so you and your agents can find it later. Nothing leaves this Mac. A name you give a meeting always wins, and so does a calendar event's title, unless it reads like a title the app makes itself, such as \"Meeting at 3:00 PM\". It uses a 3.1 GB model that downloads once. Unless you start the download yourself, it waits for your first meeting and holds off on a hotspot, in Low Data Mode, or when it would leave less than 10 GB free. It goes through your saved meetings too, newest first, one at a time, never while you record or dictate, and only while your Mac is plugged in. It starts on if your Mac has 16 GB of memory or more."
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
                Divider()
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
