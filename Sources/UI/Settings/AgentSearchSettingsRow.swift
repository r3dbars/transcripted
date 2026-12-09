// AgentSearchSettingsRow.swift
// The Agents page below the connected tools: what agents can see (one card per
// source), Smart search, recent agent activity, and the collapsed "Folders & CLI"
// disclosure. The pieces live in AgentSourceCards, AgentSmartSearchCard,
// AgentActivitySection and SearchFilesSection; the page owns their models and
// their open/close lifecycle.

import SwiftUI

struct AgentSearchSection: View {
    @ObservedObject var viewModel: SearchSettingsViewModel
    @ObservedObject var activity: AgentActivityModel

    var body: some View {
        VStack(alignment: .leading, spacing: AgentsPageLayout.sectionSpacing) {
            AgentSourcesSection(viewModel: viewModel)

            AgentSmartSearchCard(viewModel: viewModel)

            AgentActivitySection(model: activity)

            SearchFilesSection(viewModel: viewModel)
        }
        .frame(maxWidth: 620, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.settings.agent.search-model")
    }
}
