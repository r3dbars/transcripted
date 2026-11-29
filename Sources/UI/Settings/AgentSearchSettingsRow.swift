// AgentSearchSettingsRow.swift
// Settings > Agent "Better search for agents" (`AgentSearchModelController`,
// on by default). Shown only in builds whose llama-server can load the
// model. Opening it checks whether an agent is in use, which may start the
// 310 MB download.

import SwiftUI

struct AgentSearchSettingsRow: View {
    @ObservedObject var controller: AgentSearchModelController = .shared

    var body: some View {
        if controller.isFeatureAvailable {
            SettingsCard {
                HStack(spacing: 10) {
                    GeneralTitleLabel(
                        title: AgentSearchSettingsCopy.title,
                        info: GeneralInfo(title: AgentSearchSettingsCopy.title, message: AgentSearchSettingsCopy.info)
                    )

                    Spacer(minLength: 10)

                    status

                    Toggle(AgentSearchSettingsCopy.title, isOn: Binding(
                        get: { controller.isEnabled },
                        set: { controller.setEnabled($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.regular)
                    .disabled(controller.isRemovingModel)
                    .help(AgentSearchSettingsCopy.help(isEnabled: controller.isEnabled, status: controller.modelStatus))
                    .accessibilityLabel(Text(AgentSearchSettingsCopy.title))
                    .accessibilityValue(Text(controller.isEnabled ? "On" : "Off"))
                    .accessibilityIdentifier("transcripted.settings.agent.search-model")
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
            }
            .onAppear { controller.checkForAgentUse() }
        }
    }

    @ViewBuilder
    private var status: some View {
        switch AgentSearchSettingsCopy.state(
            isEnabled: controller.isEnabled,
            status: controller.modelStatus,
            agentInUse: controller.agentInUse
        ) {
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
