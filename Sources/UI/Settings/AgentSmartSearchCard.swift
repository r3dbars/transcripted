import SwiftUI

/// "Smart search" on the Agents page: what it does in plain words, which model
/// and how big, that it runs on this Mac, and the same states and actions as
/// before (Turn on, download progress, Manage, remove).
struct AgentSmartSearchCard: View {
    @ObservedObject var viewModel: SearchSettingsViewModel

    @State private var showingSmartInfoPopover = false

    var body: some View {
        if viewModel.isFeatureAvailable {
            VStack(alignment: .leading, spacing: AgentsPageLayout.labelToCard) {
                LibrarySectionLabel(text: "Smart search")

                SettingsCard {
                    VStack(alignment: .leading, spacing: AgentsPageLayout.lineGap) {
                        header
                        Text(SearchSettingsCopy.smartSearchPlainSummary)
                            .font(LibraryTokens.meta)
                            .foregroundStyle(LibraryTokens.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                        stateDetail
                    }
                    .padding(.horizontal, AgentsPageLayout.rowHorizontal)
                    .padding(.vertical, AgentsPageLayout.rowVertical)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(helpText)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("transcripted.settings.search.smarter-search-card")
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: AgentsPageLayout.labelToCard) {
            Text(SearchSettingsCopy.smartSearchTitle)
                .font(LibraryTokens.rowTitle)
                .foregroundStyle(LibraryTokens.ink)
            Text(SearchSettingsCopy.smartSearchModelLabel)
                .font(LibraryTokens.small)
                .foregroundStyle(LibraryTokens.ink2)
                .padding(.horizontal, AgentsPageLayout.chipHorizontal)
                .padding(.vertical, AgentsPageLayout.chipVertical)
                .background(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
                        .fill(DesignTokens.fillStrong)
                )
                .accessibilityLabel("Model: \(SearchSettingsCopy.smartSearchModelLabel)")
            infoButton
            Spacer(minLength: AgentsPageLayout.labelToCard)
            trailingControls
        }
    }

    @ViewBuilder
    private var trailingControls: some View {
        switch viewModel.smarterSearchPhase {
        case .unavailable:
            EmptyView()
        case .off:
            Text("Off")
                .font(LibraryTokens.meta)
                .foregroundStyle(LibraryTokens.ink3)
            Button("Turn on") {
                viewModel.turnOnSmarterSearch()
            }
            .buttonStyle(.transcriptedSecondary)
            .accessibilityIdentifier("transcripted.settings.search.turn-on")
        case .downloading(_, let detail):
            progressText(detail)
        case .waitingForNetwork:
            Text("Waiting for Wi-Fi")
                .font(LibraryTokens.meta)
                .foregroundStyle(LibraryTokens.ink2)
            Button("Download now") {
                viewModel.retrySmarterSearch()
            }
            .buttonStyle(.transcriptedSecondary)
            .accessibilityIdentifier("transcripted.settings.search.download-now")
        case .indexing(_, let detail):
            progressText(detail)
            Button("Stop") {
                viewModel.cancelIndexing()
            }
            .buttonStyle(.transcriptedQuiet)
            .accessibilityIdentifier("transcripted.settings.search.cancel-indexing")
        case .ready(let summary):
            progressText(summary)
        case .failed:
            Button("Try again") {
                viewModel.retrySmarterSearch()
            }
            .buttonStyle(.transcriptedSecondary)
            .accessibilityIdentifier("transcripted.settings.search.retry")
        }
    }

    private func progressText(_ text: String) -> some View {
        Text(text)
            .font(LibraryTokens.metaNumeric)
            .foregroundStyle(LibraryTokens.ink2)
    }

    /// Progress bar or failure line under the sentence, by state.
    @ViewBuilder
    private var stateDetail: some View {
        switch viewModel.smarterSearchPhase {
        case .downloading(let fraction, _):
            ProgressView(value: fraction)
                .progressViewStyle(.linear)
                .controlSize(.small)
                .padding(.top, AgentsPageLayout.labelToCard)
        case .indexing(let fraction, _):
            Group {
                if let fraction {
                    ProgressView(value: fraction)
                } else {
                    ProgressView()
                }
            }
            .progressViewStyle(.linear)
            .controlSize(.small)
            .padding(.top, AgentsPageLayout.labelToCard)
        case .failed(let message):
            Text(message)
                .font(LibraryTokens.meta)
                .foregroundStyle(LibraryTokens.attention)
                .fixedSize(horizontal: false, vertical: true)
        case .unavailable, .off, .waitingForNetwork, .ready:
            EmptyView()
        }
    }

    private var helpText: String {
        switch viewModel.smarterSearchPhase {
        case .off: return SearchSettingsCopy.smartSearchOffSummary
        case .downloading: return "Exact-word search already works while downloading."
        case .waitingForNetwork: return "Exact-word search already works. Download on this network to turn on Smart search."
        case .indexing: return "Exact-word search already works while indexing."
        case .ready: return "Searches by meaning locally on this Mac. Click Manage for options."
        case .failed, .unavailable: return ""
        }
    }

    // MARK: - Manage

    private var infoButton: some View {
        let isEnabled = viewModel.modelController.isEnabled
        return Button {
            showingSmartInfoPopover.toggle()
        } label: {
            Group {
                if isEnabled {
                    Text("Manage")
                        .padding(.horizontal, AgentsPageLayout.labelToCard)
                } else {
                    Image(systemName: "info.circle")
                }
            }
            .font(LibraryTokens.meta)
            .foregroundStyle(LibraryTokens.ink2)
            .frame(minWidth: LibraryTokens.minimumHitTarget, minHeight: LibraryTokens.minimumHitTarget)
        }
        .buttonStyle(SettingsHoverButtonStyle(hoverFill: LibraryTokens.rowHover))
        .help(isEnabled ? "Manage Smart search and its storage" : "About Smart search")
        .accessibilityLabel(isEnabled ? "Manage Smart search" : "About Smart search")
        .accessibilityIdentifier("transcripted.settings.search.smarter-search-info")
        .popover(isPresented: $showingSmartInfoPopover, arrowEdge: .bottom) {
            manageContent
        }
        .onChange(of: showingSmartInfoPopover) { _, isPresented in
            if !isPresented {
                viewModel.cancelTurnOffConfirmation()
            }
        }
    }

    private var manageContent: some View {
        VStack(alignment: .leading, spacing: AgentsPageLayout.labelToCard) {
            Text("How Smart search works")
                .font(LibraryTokens.rowTitle)
                .foregroundStyle(LibraryTokens.ink)

            Text(SearchSettingsCopy.smartSearchInfoHowItWorks)
                .font(LibraryTokens.meta)
                .foregroundStyle(LibraryTokens.ink2)
                .fixedSize(horizontal: false, vertical: true)

            Text(SearchSettingsCopy.smartSearchInfoDetails)
                .font(LibraryTokens.small)
                .foregroundStyle(LibraryTokens.ink3)
                .fixedSize(horizontal: false, vertical: true)

            Divider()
                .foregroundStyle(LibraryTokens.hairline)

            if viewModel.modelController.isEnabled {
                if viewModel.confirmingTurnOff {
                    Text(SearchSettingsCopy.turnOffConfirmSubtitle)
                        .font(LibraryTokens.small)
                        .foregroundStyle(LibraryTokens.ink2)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: AgentsPageLayout.labelToCard) {
                        SettingsInlineActionButton(
                            title: "Remove 310 MB",
                            tone: .destructive,
                            automationIdentifier: "transcripted.settings.search.confirm-remove"
                        ) {
                            viewModel.confirmTurnOffAndRemoveModel()
                            showingSmartInfoPopover = false
                        }

                        Button("Cancel") {
                            viewModel.cancelTurnOffConfirmation()
                        }
                        .buttonStyle(.transcriptedQuiet)
                        .accessibilityIdentifier("transcripted.settings.search.cancel-remove")
                    }
                } else {
                    SettingsInlineActionButton(
                        title: "Turn off & free 310 MB",
                        tone: .destructive,
                        automationIdentifier: "transcripted.settings.search.turn-off"
                    ) {
                        viewModel.requestTurnOffConfirmation()
                    }
                }
            } else {
                Button("Turn on Smart search (310 MB)") {
                    viewModel.turnOnSmarterSearch()
                    showingSmartInfoPopover = false
                }
                .buttonStyle(.transcriptedPrimary)
                .accessibilityIdentifier("transcripted.settings.search.popover-turn-on")
            }
        }
        .padding(AgentsPageLayout.rowHorizontal)
        .frame(width: 300, alignment: .leading)
    }
}
