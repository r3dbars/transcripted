// MeetingTitlesLocalEndpointRow.swift
// The custom server receives transcript turns only after the person
// applies a valid loopback address and model.

import SwiftUI

struct MeetingTitlesLocalEndpointRow: View {
    @ObservedObject var controller: MeetingTitlesController = .shared
    @AppStorage(MeetingTitlesLocalEndpointPreferences.enabledKey) private var isOn = false
    @State private var saved = MeetingTitlesLocalEndpointPreferences.saved()
    @State private var draft = MeetingTitlesLocalEndpointPreferences.Draft(urlString: "", model: "")

    private static let title = "Use my own local model"
    private static let disclosure = "Your server receives transcript text, speaker names and your summary instruction. Choose a server you trust to keep them on this Mac."

    private var validationMessage: String? {
        if case .failure(let error) = draft.validation { return error.message }
        return nil
    }

    private var statusMessage: String {
        if draft == saved, let validationMessage { return validationMessage }
        if draft == saved { return "New summaries use the saved server. The built-in model is the backup." }
        let current = (try? saved.validation.get()) == nil ? "the built-in model" : "the saved server"
        return [validationMessage, "Until you apply changes, meetings use \(current)."].compactMap { $0 }.joined(separator: " ")
    }

    var body: some View {
        if controller.isEnabled {
            content
                .onAppear {
                    saved = MeetingTitlesLocalEndpointPreferences.saved()
                    draft = saved
                }
                .onChange(of: isOn) { _, _ in draft = saved }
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
                        Use an OpenAI-compatible server running on this Mac at 127.0.0.1, ::1 or localhost.

                        \(Self.disclosure)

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
                Text(Self.disclosure)
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    TextField("http://127.0.0.1:11434/v1", text: $draft.urlString)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(Text("Server address"))
                        .accessibilityIdentifier("transcripted.settings.general.meeting-titles.local-endpoint.url")
                    TextField("Model name", text: $draft.model)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 160)
                        .accessibilityLabel(Text("Model name"))
                        .accessibilityIdentifier("transcripted.settings.general.meeting-titles.local-endpoint.model")
                    Button("Apply") {
                        if draft.apply() { saved = draft }
                    }
                    .buttonStyle(.transcriptedQuiet)
                    .disabled(draft == saved || validationMessage != nil)
                    .accessibilityIdentifier("transcripted.settings.general.meeting-titles.local-endpoint.apply")
                }
                .autocorrectionDisabled()
                Text(statusMessage)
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
