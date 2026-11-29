// AgentSearchSettingsRow.swift
// Settings > Agent "Better search for agents" (`AgentSearchModelController`).
// A status row, not a switch: the model downloads by itself once an agent
// is in use. Shown only in builds whose llama-server can load the model,
// and only once an agent is in use or a download or the model exists.

import SwiftUI

struct AgentSearchSettingsRow: View {
    @ObservedObject var controller: AgentSearchModelController = .shared

    var body: some View {
        if AgentSearchSettingsCopy.showsRow(
            featureAvailable: controller.isFeatureAvailable,
            isEnabled: controller.isEnabled,
            status: controller.modelStatus,
            agentInUse: controller.agentInUse
        ) {
            SettingsCard {
                HStack(spacing: 10) {
                    GeneralTitleLabel(
                        title: AgentSearchSettingsCopy.title,
                        info: GeneralInfo(title: AgentSearchSettingsCopy.title, message: AgentSearchSettingsCopy.info)
                    )

                    Spacer(minLength: 10)

                    status
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
            }
            .frame(maxWidth: 620, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("transcripted.settings.agent.search-model")
        }
    }

    @ViewBuilder
    private var status: some View {
        switch AgentSearchSettingsCopy.state(status: controller.modelStatus) {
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
            .accessibilityIdentifier("transcripted.settings.agent.search-model.progress")
        case .failed(let text):
            HStack(spacing: 8) {
                Text(text)
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.attention)
                SettingsInlineActionButton(title: "Try again", symbolName: "arrow.clockwise") {
                    controller.retry()
                }
                .accessibilityIdentifier("transcripted.settings.agent.search-model.retry")
            }
        }
    }
}
