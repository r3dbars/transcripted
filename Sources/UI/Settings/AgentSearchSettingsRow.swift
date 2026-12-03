// AgentSearchSettingsRow.swift
// Calm "Sources" section on Settings > Agent:
// Smart search single-line status + (i) explainer at the top, followed by
// Meetings, Dictations, and Writing rows (with Writing's capture controls
// tucked cleanly into a ⋯ menu), plus the collapsed "Folders & CLI" disclosure.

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

    // MARK: - Sources card

    private var whatYourAICanReadSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            LibrarySectionLabel(text: "Sources", trailing: viewModel.filteredSourcesBadge)

            SettingsCard {
                VStack(spacing: 0) {
                    if viewModel.isFeatureAvailable {
                        smartSearchTopBanner
                        Divider()
                            .foregroundStyle(LibraryTokens.hairline)
                    }

                    sourceRow(
                        title: "Meetings",
                        value: SearchSettingsCopy.meetingsSubtitle(
                            enabled: viewModel.sources.meetings,
                            fileCount: viewModel.meetingFileCount,
                            hasLoadedSnapshot: viewModel.snapshot != nil
                        ),
                        helpText: SearchSettingsCopy.meetingsHelp(
                            enabled: viewModel.sources.meetings,
                            fileCount: viewModel.meetingFileCount,
                            hasLoadedSnapshot: viewModel.snapshot != nil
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
                        value: SearchSettingsCopy.dictationsSubtitle(
                            enabled: viewModel.sources.dictations,
                            dayCount: viewModel.dictationDayCount,
                            hasLoadedSnapshot: viewModel.snapshot != nil
                        ),
                        helpText: SearchSettingsCopy.dictationsHelp(
                            enabled: viewModel.sources.dictations,
                            dayCount: viewModel.dictationDayCount,
                            hasLoadedSnapshot: viewModel.snapshot != nil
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

    // MARK: - Top row: Smart search status + (i)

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
                    detail: detail,
                    helpText: "Exact-word search already works while downloading.",
                    fraction: fraction,
                    cancelLabel: nil,
                    cancelAccessibilityId: nil,
                    onCancel: nil
                )
            case .waitingForNetwork:
                smartSearchWaitingRow
            case .indexing(let fraction, let detail):
                smartSearchProgressRow(
                    detail: detail,
                    helpText: "Exact-word search already works while indexing.",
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
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.settings.search.smarter-search-card")
    }

    private var smartSearchTitleLabel: some View {
        HStack(spacing: 5) {
            Text(SearchSettingsCopy.smartSearchTitle)
                .font(LibraryTokens.rowTitle)
                .foregroundStyle(LibraryTokens.ink)
            smartSearchInfoButton
        }
    }

    private var smartSearchOffRow: some View {
        HStack(alignment: .center, spacing: 10) {
            smartSearchTitleLabel
            Spacer(minLength: 10)
            Text("Off")
                .font(LibraryTokens.meta)
                .foregroundStyle(LibraryTokens.ink3)
            Button("Turn on") {
                viewModel.turnOnSmarterSearch()
            }
            .buttonStyle(.transcriptedSecondary)
            .accessibilityIdentifier("transcripted.settings.search.turn-on")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .help(SearchSettingsCopy.smartSearchOffSummary)
    }

    private func smartSearchProgressRow(
        detail: String,
        helpText: String,
        fraction: Double?,
        cancelLabel: String?,
        cancelAccessibilityId: String?,
        onCancel: (() -> Void)?
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                smartSearchTitleLabel
                Spacer(minLength: 8)
                Text(detail)
                    .font(LibraryTokens.meta)
                    .monospacedDigit()
                    .foregroundStyle(LibraryTokens.ink2)
                if let cancelLabel, let onCancel {
                    Button(cancelLabel, action: onCancel)
                        .buttonStyle(.transcriptedQuiet)
                        .accessibilityIdentifier(cancelAccessibilityId ?? "transcripted.settings.search.cancel-indexing")
                }
            }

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
        .padding(.vertical, 10)
        .help(helpText)
    }

    private var smartSearchWaitingRow: some View {
        HStack(alignment: .center, spacing: 10) {
            smartSearchTitleLabel
            Spacer(minLength: 10)
            Text("Waiting for Wi-Fi")
                .font(LibraryTokens.meta)
                .foregroundStyle(LibraryTokens.ink2)
            Button("Download now") {
                viewModel.retrySmarterSearch()
            }
            .buttonStyle(.transcriptedSecondary)
            .accessibilityIdentifier("transcripted.settings.search.download-now")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .help("Exact-word search already works. Download on this network to turn on Smart search.")
    }

    private func smartSearchReadyRow(summary: String) -> some View {
        HStack(alignment: .center, spacing: 10) {
            smartSearchTitleLabel
            Spacer(minLength: 10)
            Text(summary)
                .font(LibraryTokens.meta)
                .monospacedDigit()
                .foregroundStyle(LibraryTokens.ink2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .help("Searches by meaning locally on this Mac. Click ⓘ for details.")
    }

    private func smartSearchFailedRow(message: String) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                smartSearchTitleLabel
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
        .padding(.vertical, 10)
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
        value: String,
        helpText: String,
        dotColor: Color,
        isOn: Binding<Bool>,
        automationId: String,
        showsDivider: Bool
    ) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Circle()
                    .fill(dotColor.opacity(isOn.wrappedValue ? 1 : 0.35))
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)

                Text(title)
                    .font(LibraryTokens.rowTitle)
                    .foregroundStyle(LibraryTokens.ink)

                Spacer(minLength: 10)

                if !value.isEmpty {
                    Text(value)
                        .font(LibraryTokens.meta)
                        .monospacedDigit()
                        .foregroundStyle(isOn.wrappedValue ? LibraryTokens.ink2 : LibraryTokens.ink3)
                }

                Toggle(title, isOn: isOn)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityLabel("Include \(title) in AI search")
                    .accessibilityIdentifier(automationId)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .help(helpText)

            if showsDivider {
                Divider()
                    .foregroundStyle(LibraryTokens.hairline)
                    .padding(.leading, 31)
            }
        }
    }

    // MARK: - Unified Writing row (opt-in + menu-driven capture controls)

    @ViewBuilder
    private var writingSourceRow: some View {
        if viewModel.writingCaptureEnabled {
            WritingCaptureEnabledRow(
                viewModel: viewModel,
                model: viewModel.writingCardModel,
                onStopKeepFiles: { viewModel.stopWritingCaptureKeepFiles() },
                onStopAndDelete: { viewModel.stopWritingCaptureAndDeleteFiles() }
            )
        } else {
            VStack(alignment: .leading, spacing: 0) {
                sourceRow(
                    title: "Writing",
                    value: SearchSettingsCopy.writingSubtitle(
                        searchEnabled: viewModel.sources.writing,
                        captureEnabled: false,
                        dayCount: viewModel.writingDayCount,
                        hasLoadedSnapshot: viewModel.snapshot != nil
                    ),
                    helpText: SearchSettingsCopy.writingHelp(
                        searchEnabled: viewModel.sources.writing,
                        captureEnabled: false,
                        dayCount: viewModel.writingDayCount
                    ),
                    dotColor: LibraryTokens.writingStream,
                    isOn: Binding(
                        get: { viewModel.sources.writing && viewModel.writingDayCount > 0 },
                        set: { viewModel.setWritingEnabled($0) }
                    ),
                    automationId: "transcripted.settings.search.source.writing",
                    showsDivider: false
                )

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
            }
        }
    }
}

/// Writing source row with compact ⋯ options menu, mounted ONLY while Writing capture
/// is enabled (so users who haven't opted into Writing incur zero `/Applications`
/// scans or Carbon probes).
private struct WritingCaptureEnabledRow: View {
    @ObservedObject var viewModel: SearchSettingsViewModel
    @ObservedObject var model: WritingCaptureCardModel
    let onStopKeepFiles: () -> Void
    let onStopAndDelete: () -> Void

    @State private var showPickedApps = false
    @State private var confirmingStop = false
    @State private var isHoveringMenu = false

    private var pickedAppCount: Int? {
        model.scopeMode == .picked ? model.pickedBundleIdentifiers.count : nil
    }

    private var dotOpacity: Double {
        if !viewModel.sources.writing { return 0.35 }
        if model.isPaused { return 0.45 }
        return 1
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Circle()
                    .fill(LibraryTokens.writingStream.opacity(dotOpacity))
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)

                Text("Writing")
                    .font(LibraryTokens.rowTitle)
                    .foregroundStyle(LibraryTokens.ink)

                Spacer(minLength: 8)

                Text(SearchSettingsCopy.writingSubtitle(
                    searchEnabled: viewModel.sources.writing,
                    captureEnabled: true,
                    isPaused: model.isPaused,
                    pauseResumeTime: model.pauseResumeTimeText,
                    dayCount: viewModel.writingDayCount,
                    pickedAppCount: pickedAppCount,
                    hasLoadedSnapshot: viewModel.snapshot != nil
                ))
                .font(LibraryTokens.meta)
                .monospacedDigit()
                .foregroundStyle(viewModel.sources.writing ? LibraryTokens.ink2 : LibraryTokens.ink3)

                if model.isPaused {
                    Button("Resume") {
                        model.resumeCapture()
                    }
                    .buttonStyle(.transcriptedQuiet)
                    .controlSize(.small)
                    .disabled(model.isDeleting)
                    .accessibilityIdentifier("transcripted.settings.agent.writing-capture.resume")
                }

                writingOptionsMenu

                Toggle("Writing", isOn: Binding(
                    get: { viewModel.sources.writing },
                    set: { viewModel.setWritingEnabled($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityLabel("Include Writing in AI search")
                .accessibilityIdentifier("transcripted.settings.search.source.writing")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .help(SearchSettingsCopy.writingHelp(
                searchEnabled: viewModel.sources.writing,
                captureEnabled: true,
                isPaused: model.isPaused,
                pauseResumeTime: model.pauseResumeTimeText,
                dayCount: viewModel.writingDayCount,
                pickedAppCount: pickedAppCount
            ))

            if hasInlineDetail {
                VStack(alignment: .leading, spacing: 10) {
                    if model.keyboardStatus != .ready { keyboardNotice }
                    if model.saveProblem {
                        attentionNotice("Writing couldn't be saved to this folder. Check that your capture folder is writable.")
                    }
                    if model.deleteFailed {
                        attentionNotice("Some saved writing files couldn't be deleted. Try again or check the writing folder.")
                    }
                    if model.scopeMode == .picked && showPickedApps { pickedAppsList }
                    if confirmingStop { stopConfirmationBox }
                }
                .padding(.leading, 31)
                .padding(.trailing, 14)
                .padding(.bottom, 12)
                .padding(.top, 2)
            }
        }
        .onAppear { model.appear() }
        .onDisappear { model.disappear() }
    }

    private func attentionNotice(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(LibraryTokens.meta)
            .foregroundStyle(LibraryTokens.attention)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var hasInlineDetail: Bool {
        model.keyboardStatus != .ready
            || model.saveProblem
            || model.deleteFailed
            || (model.scopeMode == .picked && showPickedApps)
            || confirmingStop
    }

    private var writingOptionsMenu: some View {
        Menu {
            Section("Capture from") {
                Button {
                    model.setScopeMode(.all)
                    showPickedApps = false
                } label: {
                    if model.scopeMode == .all {
                        Label("All apps", systemImage: "checkmark")
                    } else {
                        Text("All apps")
                    }
                }

                Button {
                    model.setScopeMode(.picked)
                    showPickedApps = true
                } label: {
                    if model.scopeMode == .picked {
                        Label("Picked apps (\(model.pickedBundleIdentifiers.count))…", systemImage: "checkmark")
                    } else {
                        Text("Picked apps…")
                    }
                }
            }
            .accessibilityIdentifier("transcripted.settings.agent.writing-capture.scope")

            Divider()

            if model.isPaused {
                Button("Resume") {
                    model.resumeCapture()
                }
                .disabled(model.isDeleting)
                .accessibilityIdentifier("transcripted.settings.agent.writing-capture.resume")
            } else {
                Button("Pause 1 hour") {
                    model.pauseForOneHour()
                }
                .disabled(model.isDeleting)
                .accessibilityIdentifier("transcripted.settings.agent.writing-capture.pause")
            }

            Button("Open folder") {
                let url = model.writingFolderURL
                let target = FileManager.default.fileExists(atPath: url.path)
                    ? url
                    : url.deletingLastPathComponent()
                NSWorkspace.shared.activateFileViewerSelecting([target])
            }
            .accessibilityIdentifier("transcripted.settings.agent.writing-capture.open-folder")

            Divider()

            Button("Stop saving…", role: .destructive) {
                confirmingStop = true
            }
            .disabled(model.isDeleting)
            .accessibilityIdentifier("transcripted.settings.agent.writing-capture.delete-all")
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isHoveringMenu ? LibraryTokens.ink : LibraryTokens.ink3)
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous)
                        .fill(isHoveringMenu ? SettingsInteractionPalette.hoverFill(for: .neutral) : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { isHoveringMenu = $0 }
        .help("Writing options")
        .accessibilityLabel("Writing options")
        .accessibilityIdentifier("transcripted.settings.agent.writing-capture.options")
    }

    private var stopConfirmationBox: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Stop saving what you type? Existing files stay on this Mac unless you delete them.")
                .font(LibraryTokens.meta)
                .foregroundStyle(LibraryTokens.ink2)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button("Stop, keep files") {
                    confirmingStop = false
                    onStopKeepFiles()
                }
                .buttonStyle(.transcriptedSecondary)

                SettingsInlineActionButton(
                    title: model.isDeleting ? "Deleting…" : "Stop & delete files",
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
            HStack {
                Text("Picked apps")
                    .font(LibraryTokens.meta.weight(.medium))
                    .foregroundStyle(LibraryTokens.ink2)
                Spacer()
                Button("Done") {
                    showPickedApps = false
                }
                .buttonStyle(.transcriptedQuiet)
            }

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
