// MeetingTitlesLocalEndpointRow.swift
// Settings > Meetings, under "Titles and summaries": send titles and
// summaries to the person's own OpenAI-compatible server on this Mac instead
// of the bundled model. Off by default. Loopback addresses only
// (`MeetingTitlesLocalEndpoint.validate`); on any failure the bundled model
// runs instead.

import SwiftUI

struct MeetingTitlesLocalEndpointRow: View {
    @ObservedObject var controller: MeetingTitlesController = .shared
    @AppStorage(MeetingTitlesLocalEndpointPreferences.enabledKey) private var isOn = false
    @AppStorage(MeetingTitlesLocalEndpointPreferences.urlKey) private var urlString = ""
    @AppStorage(MeetingTitlesLocalEndpointPreferences.modelKey) private var model = ""

    private static let title = "Use my own local model"

    private var validationMessage: String? {
        if case .failure(let error) = MeetingTitlesLocalEndpoint.validate(urlString: urlString, model: model) {
            return error.message
        }
        return nil
    }

    var body: some View {
        if controller.isEnabled {
            content
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                GeneralTitleLabel(
                    title: Self.title,
                    info: GeneralInfo(
                        title: Self.title,
                        message: """
                        Send titles and summaries to an OpenAI-compatible server you already run on this Mac, like a local LLM runner. Only 127.0.0.1, ::1 and localhost are allowed, so transcripts never leave the Mac.

                        If your server fails, times out or gives a reply that can't be used, the built-in model does the meeting instead, so keep it downloaded.
                        """
                    )
                )
                Spacer(minLength: 10)
                Toggle(Self.title, isOn: $isOn)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.regular)
                    .accessibilityLabel(Text(Self.title))
                    .accessibilityValue(Text(isOn ? "On" : "Off"))
                    .accessibilityIdentifier("transcripted.settings.general.meeting-titles.local-endpoint")
            }
            if isOn {
                HStack(spacing: 8) {
                    TextField("http://127.0.0.1:11434/v1", text: $urlString)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(Text("Server address"))
                        .accessibilityIdentifier("transcripted.settings.general.meeting-titles.local-endpoint.url")
                    TextField("Model name", text: $model)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 160)
                        .accessibilityLabel(Text("Model name"))
                        .accessibilityIdentifier("transcripted.settings.general.meeting-titles.local-endpoint.model")
                }
                .autocorrectionDisabled()
                Text(validationMessage ?? "Meetings use this server first, and the built-in model if it fails.")
                    .font(LibraryTokens.meta)
                    .foregroundStyle(validationMessage == nil ? LibraryTokens.ink2 : LibraryTokens.attention)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 44)
        .overlay(alignment: .top) { SettingsRowHairline() }
    }
}
