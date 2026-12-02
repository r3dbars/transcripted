import AppKit
import SwiftUI

/// Settings' Agent page, designed around a simple two-step flow:
/// 1. Connect an AI tool (once connected, shows a green checkmark and collapses
///    the other connect options behind "Connect another tool").
/// 2. Choose what your AI can read (Smart search automatically turns on once
///    connected, followed by Meetings, Dictations, and unified Writing controls),
///    plus a single collapsed disclosure for Files, Skipped & Folders.
struct AgentConnectionSettingsPage: View {
    let writingController: WritingController
    var isWindowOpen: Bool = true

    private enum RowPhase: Equatable {
        case idle
        case connecting
        case connected
        case failed(String)
    }

    @State private var detectedAgents: Set<AgentMCPAgent> = []
    @State private var connectedAgents: Set<AgentMCPAgent> = []
    @State private var rowPhases: [AgentMCPAgent: RowPhase] = [:]
    // Raw connect-row error text, kept out of the message and behind "Copy Details".
    @State private var rowFailureDetails: [AgentMCPAgent: String] = [:]
    @State private var configRepairNotices: [AgentMCPAgent: String] = [:]
    @State private var claudeDesktopSelfTest: TranscriptedMCPSelfTest?
    @State private var copiedLocalAgentPrompt = false
    @State private var showOtherConnectTools = false
    /// False until the first detection pass finishes, so the empty state
    /// doesn't flash "No agents found" while it's still looking.
    @State private var hasLoadedAgentStates = false

    private var hasConnectedAgent: Bool {
        !connectedAgents.isEmpty
    }

    private var connectedAgentList: [AgentMCPAgent] {
        AgentMCPAgent.allCases.filter { connectedAgents.contains($0) }
    }

    private var unconnectedDetectedAgents: [AgentMCPAgent] {
        AgentMCPAgent.allCases.filter { detectedAgents.contains($0) && !connectedAgents.contains($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsPageIntro(
                title: "Agent",
                summary: "Connect your AI and choose what it can read on this Mac."
            )

            connectSection

            if hasConnectedAgent {
                AgentSearchSection(
                    writingController: writingController,
                    isWindowOpen: isWindowOpen
                )
            } else {
                preconnectReassurance
            }
        }
        .frame(maxWidth: 620, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.settings.page.agent")
        .onAppear(perform: refreshAgentStates)
    }

    // MARK: - Step 1: Connect

    private var connectSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            LibrarySectionLabel(text: hasConnectedAgent ? "Connected" : "Step 1 · Connect an AI tool")

            SettingsCard {
                VStack(spacing: 0) {
                    if hasConnectedAgent {
                        ForEach(Array(connectedAgentList.enumerated()), id: \.element.id) { index, agent in
                            agentRow(agent, isPrimaryUnconnected: false)
                            if index < connectedAgentList.count - 1 || showOtherConnectTools {
                                Divider()
                                    .foregroundStyle(LibraryTokens.hairline)
                                    .padding(.leading, 44)
                            }
                        }

                        if showOtherConnectTools {
                            unconnectedToolRows
                        }

                        expandOtherToolsButton
                    } else {
                        if !hasLoadedAgentStates {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Looking for AI tools on this Mac…")
                                    .font(LibraryTokens.meta)
                                    .foregroundStyle(LibraryTokens.ink2)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                        } else {
                            unconnectedToolRows
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var unconnectedToolRows: some View {
        let unconnected = unconnectedDetectedAgents
        ForEach(Array(unconnected.enumerated()), id: \.element.id) { index, agent in
            agentRow(agent, isPrimaryUnconnected: !hasConnectedAgent && index == 0)
            Divider()
                .foregroundStyle(LibraryTokens.hairline)
                .padding(.leading, 44)
        }

        if hasLoadedAgentStates, !detectedAgents.contains(.claudeDesktop) {
            getClaudeDesktopRow
            Divider()
                .foregroundStyle(LibraryTokens.hairline)
                .padding(.leading, 44)
        }

        copyPromptRow
    }

    private var expandOtherToolsButton: some View {
        Button {
            showOtherConnectTools.toggle()
        } label: {
            HStack(spacing: 8) {
                Text(otherToolsDisclosureTitle)
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink2)
                Spacer(minLength: 8)
                Image(systemName: showOtherConnectTools ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(LibraryTokens.ink3)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(LibraryTokens.raisedFill.opacity(0.6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .top) {
            Divider().foregroundStyle(LibraryTokens.hairline)
        }
        .accessibilityIdentifier("transcripted.settings.agent.more-tools")
    }

    private var otherToolsDisclosureTitle: String {
        if showOtherConnectTools {
            return "Hide other tools"
        }
        let names = unconnectedDetectedAgents.prefix(2).map(\.displayName)
        if names.isEmpty {
            return "Connect another tool or copy setup prompt"
        }
        return "Connect another tool (\(names.joined(separator: ", ")), or copy prompt)"
    }

    private var preconnectReassurance: some View {
        Text(SearchSettingsCopy.preconnectReassurance)
            .font(LibraryTokens.meta)
            .foregroundStyle(LibraryTokens.ink2)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(
                RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous)
                    .strokeBorder(LibraryTokens.hairline, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            )
    }

    // MARK: - Agent rows

    private func agentRow(_ agent: AgentMCPAgent, isPrimaryUnconnected: Bool) -> some View {
        let phase = rowPhases[agent] ?? .idle
        let isConnected = connectedAgents.contains(agent)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: agentSymbol(agent))
                    .font(TextRole.body.font(weight: .medium))
                    .foregroundStyle(LibraryTokens.ink2)
                    .frame(width: 20, alignment: .center)

                VStack(alignment: .leading, spacing: 2) {
                    Text(agent.displayName)
                        .font(LibraryTokens.rowTitle)
                        .foregroundStyle(LibraryTokens.ink)
                    Text(agentRowDetail(agent, isConnected: isConnected, phase: phase))
                        .font(LibraryTokens.meta)
                        .foregroundStyle(LibraryTokens.ink2)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 12)

                if phase == .connecting {
                    ProgressView()
                        .controlSize(.small)
                } else if isConnected {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(LibraryTokens.accent)
                        Text("Connected")
                            .font(LibraryTokens.meta.weight(.medium))
                            .foregroundStyle(LibraryTokens.ink2)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("transcripted.settings.agent.connected.\(agent.rawValue)")
                } else if isPrimaryUnconnected {
                    Button(connectButtonTitle(for: phase)) {
                        connect(agent)
                    }
                    .buttonStyle(.transcriptedPrimary)
                    .accessibilityIdentifier("transcripted.settings.agent.connect.\(agent.rawValue)")
                } else {
                    SettingsInlineActionButton(
                        title: connectButtonTitle(for: phase),
                        tone: .neutral,
                        automationIdentifier: "transcripted.settings.agent.connect.\(agent.rawValue)"
                    ) {
                        connect(agent)
                    }
                }
            }

            if case .failed(let message) = phase {
                failureNotice(
                    message: message,
                    details: rowFailureDetails[agent],
                    detailsAutomationIdentifier: "transcripted.settings.agent.connect-error-details.\(agent.rawValue)"
                )
            }

            if let configRepairNotice = configRepairNotices[agent] {
                Label(configRepairNotice, systemImage: "exclamationmark.triangle.fill")
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.attention)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if agent == .claudeDesktop, let claudeDesktopSelfTest {
                Text("\(claudeDesktopSelfTest.meetingFileCount) meetings, \(claudeDesktopSelfTest.dictationFileCount) dictation files visible.")
                    .font(LibraryTokens.meta)
                    .monospacedDigit()
                    .foregroundStyle(LibraryTokens.ink2)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var copyPromptRow: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "ellipsis.circle")
                .font(TextRole.body.font(weight: .medium))
                .foregroundStyle(LibraryTokens.ink2)
                .frame(width: 20, alignment: .center)

            VStack(alignment: .leading, spacing: 2) {
                Text("Something else")
                    .font(LibraryTokens.rowTitle)
                    .foregroundStyle(LibraryTokens.ink)
                Text("Copy a setup prompt for any AI")
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink2)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            SettingsInlineActionButton(
                title: copiedLocalAgentPrompt ? "Copied" : "Copy prompt",
                symbolName: copiedLocalAgentPrompt ? "checkmark" : "doc.on.doc",
                automationIdentifier: "transcripted.settings.agent.copy-prompt"
            ) {
                ActivationTelemetry.trackAgentSetupCTA(
                    setupKind: .localPrompt,
                    agentTarget: .localAgent,
                    surface: .agentSettings
                )
                ActivationTelemetry.trackAgentPromptAction(
                    promptKind: .localAgentPrompt,
                    actionKind: .copied,
                    agentTarget: .localAgent,
                    surface: .agentSettings
                )
                copyText(
                    AgentConnectionGuide.starterPrompt(filename: nil),
                    showingCopiedFeedback: $copiedLocalAgentPrompt
                )
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var getClaudeDesktopRow: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: agentSymbol(.claudeDesktop))
                .font(TextRole.body.font(weight: .medium))
                .foregroundStyle(LibraryTokens.ink2)
                .frame(width: 20, alignment: .center)

            VStack(alignment: .leading, spacing: 2) {
                Text(AgentMCPAgent.claudeDesktop.displayName)
                    .font(LibraryTokens.rowTitle)
                    .foregroundStyle(LibraryTokens.ink)
                Text("Not on this Mac")
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink2)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            SettingsInlineActionButton(
                title: "Get",
                symbolName: "arrow.down.circle",
                automationIdentifier: "transcripted.settings.agent.get-claude-desktop"
            ) {
                openClaudeDesktopDownload()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func agentSymbol(_ agent: AgentMCPAgent) -> String {
        switch agent {
        case .claudeDesktop: return "bubble.left.and.text.bubble.right"
        case .claudeCode: return "terminal"
        case .codex: return "chevron.left.forwardslash.chevron.right"
        case .cursor: return "cursorarrow.rays"
        }
    }

    private func agentRowDetail(_ agent: AgentMCPAgent, isConnected: Bool, phase: RowPhase) -> String {
        if isConnected {
            if phase == .connected {
                return "Restart \(agent.displayName) to finish."
            }
            switch agent {
            case .claudeDesktop:
                return "Desktop app · restart after updates"
            case .claudeCode, .codex, .cursor:
                return "\(agentKind(agent)) · restart if running"
            }
        }
        return agentKind(agent)
    }

    /// Plain words for what each agent is ("Terminal", not "CLI").
    private func agentKind(_ agent: AgentMCPAgent) -> String {
        switch agent {
        case .claudeDesktop: return "Desktop app"
        case .claudeCode: return "Terminal"
        case .codex: return "App and terminal"
        case .cursor: return "Editor"
        }
    }

    private func connectButtonTitle(for phase: RowPhase) -> String {
        if case .failed = phase { return "Try again" }
        return "Connect"
    }

    /// Plain-words failure line plus a subtle "Copy Details" reveal for the raw
    /// error. The triggering control (Connect / Try again) is the retry.
    @ViewBuilder
    private func failureNotice(
        message: String,
        details: String?,
        detailsAutomationIdentifier: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(LibraryTokens.meta)
                .foregroundStyle(LibraryTokens.attention)
                .fixedSize(horizontal: false, vertical: true)

            if let details {
                Button(AgentSetupFailureCopy.detailsTitle) {
                    copyText(details)
                }
                .buttonStyle(.transcriptedQuiet)
                .controlSize(.small)
                .accessibilityIdentifier(detailsAutomationIdentifier)
            }
        }
    }

    // MARK: - Detection & connect

    private func refreshAgentStates() {
        Task {
            let states = await Task.detached(priority: .userInitiated) { () -> (detected: Set<AgentMCPAgent>, connected: Set<AgentMCPAgent>) in
                var detected: Set<AgentMCPAgent> = []
                var connected: Set<AgentMCPAgent> = []
                for agent in AgentMCPAgent.allCases {
                    if AgentMCPConnector.isDetected(agent) {
                        detected.insert(agent)
                    }
                    if AgentMCPConnector.isConnected(agent) {
                        connected.insert(agent)
                    }
                }
                return (detected, connected)
            }.value

            // Connected agents stay listed even if detection misses them —
            // the user clearly has the agent if its config points at us.
            detectedAgents = states.detected.union(states.connected)
            connectedAgents = states.connected
            hasLoadedAgentStates = true
            // Fresh on-disk state supersedes stale per-row phases (e.g. an
            // old failure message); only in-flight connects survive.
            rowPhases = rowPhases.filter { $0.value == .connecting }
        }
    }

    private func connect(_ agent: AgentMCPAgent) {
        guard rowPhases[agent] != .connecting else { return }
        let previousPhase = rowPhases[agent] ?? .idle
        let priorStatus = AgentSetupLifecycleTelemetry.priorStatus(for: agent)
        let isRetry: Bool
        if case .failed = previousPhase {
            isRetry = true
        } else {
            isRetry = false
        }
        let lifecycleTarget = AgentSetupLifecycleTelemetry.agentTarget(for: agent)
        let lifecycleSetupKind = AgentSetupLifecycleTelemetry.setupKind(for: agent)
        let lifecycleRepairKind = AgentSetupLifecycleTelemetry.repairKind(for: priorStatus)
        let startedAt = CFAbsoluteTimeGetCurrent()

        rowPhases[agent] = .connecting
        rowFailureDetails[agent] = nil
        configRepairNotices[agent] = nil
        if agent == .claudeDesktop {
            claudeDesktopSelfTest = nil
        }
        AgentSetupLifecycleTelemetry.track(
            agentTarget: lifecycleTarget,
            setupKind: lifecycleSetupKind,
            surface: .agentSettings,
            stage: .start,
            outcome: AgentSetupLifecycleTelemetry.startOutcome(isRetry: isRetry, priorStatus: priorStatus),
            priorStatus: priorStatus,
            repairKind: lifecycleRepairKind
        )

        Task {
            do {
                let outcome = try await Task.detached(priority: .userInitiated) { () -> (selfTest: TranscriptedMCPSelfTest?, replacedConfigBackupURL: URL?) in
                    if agent == .claudeDesktop {
                        let result = try ClaudeDesktopIntegrationInstaller.installForClaudeDesktop()
                        return (result.selfTest, result.backupURL)
                    }
                    let helper = try AgentMCPConnector.ensureHelperInstalled()
                    if let helperRepairKind = AgentSetupLifecycleTelemetry.repairKind(for: helper.action) {
                        AgentSetupLifecycleTelemetry.track(
                            agentTarget: lifecycleTarget,
                            setupKind: lifecycleSetupKind,
                            surface: .agentSettings,
                            stage: .helperInstall,
                            outcome: .advanced,
                            priorStatus: priorStatus,
                            repairKind: helperRepairKind
                        )
                    }
                    let result = try AgentMCPConnector.connect(agent, helperCommandPath: helper.path)
                    AgentSetupLifecycleTelemetry.track(
                        agentTarget: lifecycleTarget,
                        setupKind: lifecycleSetupKind,
                        surface: .agentSettings,
                        stage: .agentConfig,
                        outcome: .advanced,
                        priorStatus: priorStatus,
                        repairKind: lifecycleRepairKind
                    )
                    return (nil, result.replacedConfigBackupURL)
                }.value

                rowPhases[agent] = .connected
                connectedAgents.insert(agent)
                showOtherConnectTools = false
                // Connecting an agent turns Smart search on automatically over Wi-Fi
                // unless the user previously opted out.
                AgentSearchModelController.shared.enableOnAgentConnect()
                if agent == .claudeDesktop {
                    claudeDesktopSelfTest = outcome.selfTest
                    AgentSetupLifecycleTelemetry.track(
                        agentTarget: lifecycleTarget,
                        setupKind: lifecycleSetupKind,
                        surface: .agentSettings,
                        stage: .verification,
                        outcome: .verified,
                        priorStatus: priorStatus,
                        repairKind: lifecycleRepairKind
                    )
                }
                if let backupURL = outcome.replacedConfigBackupURL {
                    configRepairNotices[agent] = AgentSetupFailureCopy.replacedSettingsFile(
                        agentName: agent.displayName,
                        backupFilename: backupURL.lastPathComponent
                    )
                }
                AgentSetupLifecycleTelemetry.track(
                    agentTarget: lifecycleTarget,
                    setupKind: lifecycleSetupKind,
                    surface: .agentSettings,
                    stage: .finish,
                    outcome: .installed,
                    priorStatus: priorStatus,
                    repairKind: lifecycleRepairKind,
                    durationSeconds: CFAbsoluteTimeGetCurrent() - startedAt
                )
                trackConnect(agent, priorStatus: priorStatus, result: .success)
            } catch {
                let failure = AgentSetupFailureCopy.connectFailure(agentName: agent.displayName, error: error)
                rowPhases[agent] = .failed(failure.message)
                rowFailureDetails[agent] = failure.details
                AgentSetupLifecycleTelemetry.track(
                    agentTarget: lifecycleTarget,
                    setupKind: lifecycleSetupKind,
                    surface: .agentSettings,
                    stage: .finish,
                    outcome: AgentSetupLifecycleTelemetry.failureOutcome(for: error),
                    priorStatus: priorStatus,
                    repairKind: lifecycleRepairKind,
                    failureKind: AgentSetupLifecycleTelemetry.failureKind(for: error),
                    durationSeconds: CFAbsoluteTimeGetCurrent() - startedAt
                )
                trackConnect(agent, priorStatus: priorStatus, result: .failed)
            }
        }
    }

    private func trackConnect(
        _ agent: AgentMCPAgent,
        priorStatus: ActivationTelemetry.AgentSetupPriorStatus,
        result: ActivationTelemetry.AgentSetupResult
    ) {
        let setupKind: ActivationTelemetry.AgentSetupKind
        let agentTarget: ActivationTelemetry.AgentTarget
        switch agent {
        case .claudeDesktop:
            setupKind = .claudeDesktop
            agentTarget = .claudeDesktop
        case .claudeCode:
            setupKind = .claudeCode
            agentTarget = .claudeCode
        case .codex:
            setupKind = .codexTools
            agentTarget = .codex
        case .cursor:
            setupKind = .cursor
            agentTarget = .cursor
        }

        ActivationTelemetry.trackAgentSetupCTA(
            setupKind: setupKind,
            agentTarget: agentTarget,
            surface: .agentSettings,
            priorStatus: priorStatus,
            result: result
        )
    }

    // MARK: - Small helpers

    private func copyText(_ text: String, showingCopiedFeedback copiedFlag: Binding<Bool>? = nil) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)

        guard let copiedFlag else { return }
        showCopiedFeedback(copiedFlag)
    }

    private func showCopiedFeedback(_ flag: Binding<Bool>) {
        flag.wrappedValue = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            flag.wrappedValue = false
        }
    }

    private func openClaudeDesktopDownload() {
        guard let url = URL(string: "https://claude.ai/download") else { return }
        ActivationTelemetry.trackAgentSetupCTA(
            setupKind: .claudeDesktop,
            agentTarget: .claudeDesktop,
            surface: .agentSettings,
            priorStatus: .notInstalled
        )
        NSWorkspace.shared.open(url)
    }
}
