// AgentSearchSettingsRow.swift
// Unified "What your AI can read" section on Settings > Agent:
// Smart search status + (i) explainer at the top, followed by Meetings,
// Dictations, and full inline Writing opt-in & capture controls, plus the
// collapsed bottom disclosure for Files, Skipped, Folders & CLI.

import AppKit
import SwiftUI

struct AgentSearchSection: View {
    @StateObject private var viewModel: SearchSettingsViewModel
    let isWindowOpen: Bool

    @State private var showingSmartInfoPopover = false

    init(
        writingController: WritingController,
        isWindowOpen: Bool
    ) {
        _viewModel = StateObject(wrappedValue: SearchSettingsViewModel(writingController: writingController))
        self.isWindowOpen = isWindowOpen
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            whatYourAICanReadSection

            SearchFilesSection(viewModel: viewModel)
        }
        .frame(maxWidth: 620, alignment: .leading)
        .onAppear {
            if isWindowOpen {
                viewModel.appear()
            }
        }
        .onDisappear {
            viewModel.disappear()
        }
        .onChange(of: isWindowOpen) { _, open in
            viewModel.handleWindowOpenChange(open)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.settings.agent.search-model")
    }

    // MARK: - Unified "What your AI can read" card

    private var whatYourAICanReadSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            LibrarySectionLabel(text: "What your AI can read", trailing: viewModel.sourcesSummary)

            SettingsCard {
                VStack(spacing: 0) {
                    if viewModel.isFeatureAvailable {
                        smartSearchTopBanner
                        Divider()
                            .foregroundStyle(LibraryTokens.hairline)
                    }

                    sourceRow(
                        title: "Meetings",
                        subtitle: SearchSettingsCopy.meetingsSubtitle(
                            enabled: viewModel.sources.meetings,
                            fileCount: viewModel.meetingFileCount
                        ),
                        dotColor: LibraryTokens.meetingsStream,
                        isOn: Binding(
                            get: { viewModel.sources.meetings },
                            set: { viewModel.setMeetingsEnabled($0) }
                        ),
                        automationId: "transcripted.settings.search.source.meetings",
                        showsDivider: true
                    )

                    sourceRow(
                        title: "Dictations",
                        subtitle: SearchSettingsCopy.dictationsSubtitle(
                            enabled: viewModel.sources.dictations,
                            dayCount: viewModel.dictationDayCount
                        ),
                        dotColor: LibraryTokens.dictationStream,
                        isOn: Binding(
                            get: { viewModel.sources.dictations },
                            set: { viewModel.setDictationsEnabled($0) }
                        ),
                        automationId: "transcripted.settings.search.source.dictations",
                        showsDivider: true
                    )

                    writingSourceRow
                }
            }
        }
    }

    // MARK: - Top banner: Smart search status + (i)

    @ViewBuilder
    private var smartSearchTopBanner: some View {
        Group {
            switch viewModel.smarterSearchPhase {
            case .unavailable:
                EmptyView()
            case .off:
                smartSearchOffRow
            case .downloading(let fraction, let detail):
                smartSearchProgressRow(
                    title: "Getting smart search ready…",
                    subtitle: "\(detail) · exact-word search already works",
                    fraction: fraction,
                    cancelLabel: nil,
                    cancelAccessibilityId: nil,
                    onCancel: nil
                )
            case .waitingForNetwork:
                smartSearchWaitingRow
            case .indexing(let fraction, let detail):
                smartSearchProgressRow(
                    title: "Getting smart search ready…",
                    subtitle: detail,
                    fraction: fraction,
                    cancelLabel: "Stop",
                    cancelAccessibilityId: "transcripted.settings.search.cancel-indexing",
                    onCancel: { viewModel.cancelIndexing() }
                )
            case .ready(let summary):
                smartSearchReadyRow(summary: summary)
            case .failed(let message):
                smartSearchFailedRow(message: message)
            }
        }
        .background(LibraryTokens.raisedFill.opacity(0.6))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.settings.search.smarter-search-card")
    }

    private var smartSearchOffRow: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(SearchSettingsCopy.smartSearchOffTitle)
                        .font(LibraryTokens.rowTitle)
                        .foregroundStyle(LibraryTokens.ink)
                    smartSearchInfoButton
                }
                Text(SearchSettingsCopy.smartSearchOffSummary)
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 10)

            Button("Turn on") {
                viewModel.turnOnSmarterSearch()
            }
            .buttonStyle(.transcriptedSecondary)
            .accessibilityIdentifier("transcripted.settings.search.turn-on")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func smartSearchProgressRow(
        title: String,
        subtitle: String,
        fraction: Double?,
        cancelLabel: String?,
        cancelAccessibilityId: String?,
        onCancel: (() -> Void)?
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                HStack(spacing: 5) {
                    Text(title)
                        .font(LibraryTokens.rowTitle)
                        .foregroundStyle(LibraryTokens.ink)
                    smartSearchInfoButton
                }
                Spacer(minLength: 8)
                if let cancelLabel, let onCancel {
                    Button(cancelLabel, action: onCancel)
                        .buttonStyle(.transcriptedQuiet)
                        .accessibilityIdentifier(cancelAccessibilityId ?? "transcripted.settings.search.cancel-indexing")
                }
            }

            Text(subtitle)
                .font(LibraryTokens.meta)
                .monospacedDigit()
                .foregroundStyle(LibraryTokens.ink2)
                .fixedSize(horizontal: false, vertical: true)

            if let fraction {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var smartSearchWaitingRow: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text("Smart search is waiting for Wi-Fi")
                        .font(LibraryTokens.rowTitle)
                        .foregroundStyle(LibraryTokens.ink)
                    smartSearchInfoButton
                }
                Text("Exact-word search already works")
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink2)
            }

            Spacer(minLength: 10)

            Button("Download on this network") {
                viewModel.retrySmarterSearch()
            }
            .buttonStyle(.transcriptedSecondary)
            .accessibilityIdentifier("transcripted.settings.search.download-now")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func smartSearchReadyRow(summary: String) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(SearchSettingsCopy.smartSearchOnTitle)
                        .font(LibraryTokens.rowTitle)
                        .foregroundStyle(LibraryTokens.ink)
                    smartSearchInfoButton
                }
                Text(summary)
                    .font(LibraryTokens.meta)
                    .monospacedDigit()
                    .foregroundStyle(LibraryTokens.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 10)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func smartSearchFailedRow(message: String) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(SearchSettingsCopy.smartSearchTitle)
                        .font(LibraryTokens.rowTitle)
                        .foregroundStyle(LibraryTokens.ink)
                    smartSearchInfoButton
                }
                Text(message)
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.attention)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 10)

            Button("Try again") {
                viewModel.retrySmarterSearch()
            }
            .buttonStyle(.transcriptedSecondary)
            .accessibilityIdentifier("transcripted.settings.search.retry")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var smartSearchInfoButton: some View {
        Button {
            showingSmartInfoPopover.toggle()
        } label: {
            Image(systemName: "info.circle")
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(LibraryTokens.ink3)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("About Smart search")
        .accessibilityIdentifier("transcripted.settings.search.smarter-search-info")
        .popover(isPresented: $showingSmartInfoPopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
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

                        HStack(spacing: 8) {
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
            .padding(14)
            .frame(width: 300, alignment: .leading)
        }
    }

    // MARK: - Source rows

    private func sourceRow(
        title: String,
        subtitle: String,
        dotColor: Color,
        isOn: Binding<Bool>,
        automationId: String,
        showsDivider: Bool
    ) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(LibraryTokens.rowTitle)
                        .foregroundStyle(LibraryTokens.ink)
                    Text(subtitle)
                        .font(LibraryTokens.meta)
                        .foregroundStyle(LibraryTokens.ink2)
                }

                Spacer(minLength: 10)

                Toggle(title, isOn: isOn)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityLabel("Include \(title) in AI search")
                    .accessibilityIdentifier(automationId)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            if showsDivider {
                Divider()
                    .foregroundStyle(LibraryTokens.hairline)
                    .padding(.leading, 31)
            }
        }
    }

    // MARK: - Unified Writing row (opt-in + full inline controls)

    private var writingSourceRow: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Circle()
                    .fill(LibraryTokens.writingStream)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Writing")
                        .font(LibraryTokens.rowTitle)
                        .foregroundStyle(LibraryTokens.ink)
                    Text(SearchSettingsCopy.writingSubtitle(
                        searchEnabled: viewModel.sources.writing,
                        captureEnabled: viewModel.writingCaptureEnabled,
                        isPaused: viewModel.writingCardModel.isPaused,
                        pauseResumeTime: viewModel.writingCardModel.pauseResumeTimeText,
                        dayCount: viewModel.writingDayCount,
                        hasLoadedSnapshot: viewModel.snapshot != nil
                    ))
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 10)

                Toggle("Writing", isOn: Binding(
                    get: {
                        viewModel.sources.writing && (viewModel.writingCaptureEnabled || viewModel.writingDayCount > 0)
                    },
                    set: { viewModel.setWritingEnabled($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityLabel("Include Writing in AI search")
                .accessibilityIdentifier("transcripted.settings.search.source.writing")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            if viewModel.confirmingWritingOptIn {
                VStack(alignment: .leading, spacing: 8) {
                    Text(SearchSettingsCopy.writingConsentMessage)
                        .font(LibraryTokens.meta)
                        .foregroundStyle(LibraryTokens.ink2)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        Button("Turn on writing capture") {
                            viewModel.confirmTurnOnWritingCapture()
                        }
                        .buttonStyle(.transcriptedPrimary)
                        .accessibilityIdentifier("transcripted.settings.search.writing-consent.confirm")

                        Button("Not now") {
                            viewModel.cancelTurnOnWritingCapture()
                        }
                        .buttonStyle(.transcriptedQuiet)
                        .accessibilityIdentifier("transcripted.settings.search.writing-consent.cancel")
                    }
                }
                .padding(.leading, 31)
                .padding(.trailing, 14)
                .padding(.bottom, 12)
                .padding(.top, 2)
            }

            if viewModel.writingCaptureEnabled {
                InlineWritingCaptureControls(
                    model: viewModel.writingCardModel,
                    onStopKeepFiles: { viewModel.stopWritingCaptureKeepFiles() },
                    onStopAndDelete: { viewModel.stopWritingCaptureAndDeleteFiles() },
                    onOpenFolder: { viewModel.openFoldersDrawer() }
                )
            }
        }
    }
}

/// Full inline Writing capture controls mounted ONLY while Writing capture is enabled
/// (so users who haven't opted into Writing incur zero `/Applications` scans or Carbon probes).
private struct InlineWritingCaptureControls: View {
    @ObservedObject var model: WritingCaptureCardModel
    let onStopKeepFiles: () -> Void
    let onStopAndDelete: () -> Void
    let onOpenFolder: () -> Void

    @State private var showPickedApps = false
    @State private var confirmingStop = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.keyboardStatus != .ready {
                keyboardNotice
            }

            if model.saveProblem {
                Label(
                    "Writing couldn't be saved to this folder. Check that your capture folder is writable.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(LibraryTokens.meta)
                .foregroundStyle(LibraryTokens.attention)
                .fixedSize(horizontal: false, vertical: true)
            }

            if model.deleteFailed {
                Label(
                    "Some saved writing files couldn't be deleted. Try again or check the writing folder.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(LibraryTokens.meta)
                .foregroundStyle(LibraryTokens.attention)
                .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Picker("Apps to capture", selection: Binding(
                    get: { model.scopeMode },
                    set: { newMode in
                        model.setScopeMode(newMode)
                        showPickedApps = (newMode == .picked)
                    }
                )) {
                    Text("All apps").tag(WritingCaptureCardModel.ScopeMode.all)
                    Text("Picked apps").tag(WritingCaptureCardModel.ScopeMode.picked)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(maxWidth: 180)
                .accessibilityIdentifier("transcripted.settings.agent.writing-capture.scope")

                if model.scopeMode == .picked {
                    Button(showPickedApps ? "Hide apps" : "Apps (\(model.pickedBundleIdentifiers.count))") {
                        showPickedApps.toggle()
                    }
                    .buttonStyle(.transcriptedQuiet)
                }

                Spacer(minLength: 4)

                if model.isPaused {
                    SettingsInlineActionButton(
                        title: "Resume",
                        symbolName: "play.fill",
                        automationIdentifier: "transcripted.settings.agent.writing-capture.resume"
                    ) {
                        model.resumeCapture()
                    }
                    .disabled(model.isDeleting)
                } else {
                    SettingsInlineActionButton(
                        title: "Pause 1 hour",
                        symbolName: "pause.fill",
                        automationIdentifier: "transcripted.settings.agent.writing-capture.pause"
                    ) {
                        model.pauseForOneHour()
                    }
                    .disabled(model.isDeleting)
                }

                Button("Folder") {
                    let url = model.writingFolderURL
                    let target = FileManager.default.fileExists(atPath: url.path)
                        ? url
                        : url.deletingLastPathComponent()
                    NSWorkspace.shared.activateFileViewerSelecting([target])
                }
                .buttonStyle(.transcriptedQuiet)
                .accessibilityIdentifier("transcripted.settings.agent.writing-capture.open-folder")

                Button("Stop saving…") {
                    confirmingStop.toggle()
                }
                .buttonStyle(.transcriptedQuiet)
                .disabled(model.isDeleting)
                .accessibilityIdentifier("transcripted.settings.agent.writing-capture.delete-all")
            }

            if model.scopeMode == .picked && showPickedApps {
                pickedAppsList
            }

            if confirmingStop {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Stop saving what you type? Your existing writing files stay on this Mac, or you can delete them too.")
                        .font(LibraryTokens.meta)
                        .foregroundStyle(LibraryTokens.ink2)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        Button("Stop saving, keep files") {
                            confirmingStop = false
                            onStopKeepFiles()
                        }
                        .buttonStyle(.transcriptedSecondary)

                        SettingsInlineActionButton(
                            title: model.isDeleting ? "Deleting…" : "Stop & delete saved writing",
                            tone: .destructive,
                            automationIdentifier: "transcripted.settings.agent.writing-capture.delete-all.confirm"
                        ) {
                            confirmingStop = false
                            onStopAndDelete()
                        }
                        .disabled(model.isDeleting)

                        Button("Cancel") {
                            confirmingStop = false
                        }
                        .buttonStyle(.transcriptedQuiet)
                    }
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous)
                        .fill(LibraryTokens.contentBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous)
                        .strokeBorder(LibraryTokens.hairline, lineWidth: 1)
                )
            }
        }
        .padding(.leading, 31)
        .padding(.trailing, 14)
        .padding(.bottom, 12)
        .padding(.top, 2)
        .onAppear { model.appear() }
        .onDisappear { model.disappear() }
    }

    @ViewBuilder
    private var keyboardNotice: some View {
        HStack(spacing: 8) {
            switch model.keyboardStatus {
            case .checking:
                ProgressView().controlSize(.small)
                Text("Checking keyboard input source…")
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink2)
            case .ready:
                EmptyView()
            case .enabledNotSelected:
                Text("Select Transcripted in Input Sources to start capturing")
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.attention)
                Spacer(minLength: 6)
                SettingsInlineActionButton(title: "Select") {
                    model.openKeyboardSettings()
                }
            case .needsUserToAdd:
                Text("Add Transcripted in Keyboard settings")
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.attention)
                Spacer(minLength: 6)
                SettingsInlineActionButton(title: "Open Keyboard Settings") {
                    model.openKeyboardSettings()
                }
            case .needsRelogin:
                Text("Log out & back in, then add Transcripted in Keyboard settings")
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.attention)
                Spacer(minLength: 6)
                SettingsInlineActionButton(title: "Open Keyboard Settings") {
                    model.openKeyboardSettings()
                }
            }
        }
        .accessibilityIdentifier("transcripted.settings.agent.writing-capture.keyboard")
    }

    private var pickedAppsList: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.appChoices.isEmpty {
                Text("Loading installed apps…")
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink2)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(model.appChoices) { app in
                            let selected = model.pickedBundleIdentifiers.contains(app.bundleIdentifier)
                            Button {
                                model.togglePickedApp(app.bundleIdentifier)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: selected ? "checkmark.square.fill" : "square")
                                        .foregroundStyle(selected ? LibraryTokens.ink : LibraryTokens.ink3)
                                    Text(app.name)
                                        .font(LibraryTokens.body)
                                        .foregroundStyle(LibraryTokens.ink)
                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(8)
                }
                .frame(maxHeight: 160)
                .background(
                    RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous)
                        .fill(LibraryTokens.contentBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous)
                        .strokeBorder(LibraryTokens.hairline, lineWidth: 1)
                )
            }
        }
    }
}
