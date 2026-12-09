import AppKit
import SwiftUI

/// Writing source row with compact ⋯ options menu, mounted ONLY while Writing capture
/// is enabled (so users who haven't opted into Writing incur zero `/Applications`
/// scans or Carbon probes).
struct WritingCaptureEnabledRow: View {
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
                .disabled(!viewModel.hasLoadedSources)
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
                    if model.startFailed {
                        attentionNotice("Writing capture couldn't start, so nothing is being saved. If another copy of Transcripted is open, quit it, then reopen Transcripted.")
                    }
                    if model.saveProblem {
                        attentionNotice("Writing couldn't be saved to this folder. Check that your capture folder is writable.")
                    }
                    if model.isDeleting {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Deleting saved writing…")
                                .font(LibraryTokens.meta)
                                .foregroundStyle(LibraryTokens.ink2)
                        }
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
            || model.startFailed
            || model.saveProblem
            || model.isDeleting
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
                .accessibilityIdentifier("transcripted.settings.agent.writing-capture.menu.resume")
            } else {
                Button("Pause 1 hour") {
                    model.pauseForOneHour()
                }
                .disabled(model.isDeleting || !model.isRunning)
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
                SettingsInlineActionButton(title: "Open Keyboard settings") {
                    model.openKeyboardSettings()
                }
            case .needsRelogin:
                Text("Log out & back in, then add Transcripted in Keyboard settings")
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.attention)
                Spacer(minLength: 6)
                SettingsInlineActionButton(title: "Open Keyboard settings") {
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
                            .accessibilityAddTraits(selected ? .isSelected : [])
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
