import AppKit
import SwiftUI

/// Single collapsed bottom disclosure on the Agent page combining Searchable files,
/// Skipped files, Watched folders, and the Terminal CLI link without visual clutter.
struct SearchFilesSection: View {
    @ObservedObject var viewModel: SearchSettingsViewModel
    @State private var copiedFolderPaths = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            disclosureToggle

            if viewModel.detailsExpanded {
                SettingsCard {
                    VStack(spacing: 0) {
                        tabHeader

                        Divider()
                            .foregroundStyle(LibraryTokens.hairline)

                        if let message = viewModel.snapshotLoadErrorMessage {
                            snapshotLoadErrorRow(message)
                            if viewModel.selectedFileTab == .folders {
                                Divider()
                                    .foregroundStyle(LibraryTokens.hairline)
                                foldersList
                            }
                        } else if viewModel.isLoadingSnapshot && viewModel.snapshot == nil {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Checking your folders…")
                                    .font(LibraryTokens.meta)
                                    .foregroundStyle(LibraryTokens.ink2)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                        } else {
                            switch viewModel.selectedFileTab {
                            case .searchable:
                                filterBar
                                searchableList
                            case .skipped:
                                filterBar
                                skippedList
                            case .folders:
                                foldersList
                            }
                        }
                    }
                }

                Link(destination: AgentConnectionGuide.cliDocumentationURL) {
                    Label("Transcribe files from Terminal", systemImage: "terminal")
                        .font(LibraryTokens.meta)
                }
                .help("Import files from Terminal or automate a folder")
                .accessibilityIdentifier("transcripted.settings.agent.cli-docs")
                .padding(.top, 2)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.settings.search.files-section")
    }

    // MARK: - Collapsed toggle line

    private var disclosureToggle: some View {
        Button {
            viewModel.detailsExpanded.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: viewModel.detailsExpanded ? "chevron.down" : "chevron.right")
                    .font(DesignTokens.IconSize.chevron.font(weight: .semibold))
                    .foregroundStyle(LibraryTokens.ink3)
                    .frame(width: 10)
                Text("Folders & CLI")
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink2)
            }
            .padding(.horizontal, 8)
            .frame(minHeight: LibraryTokens.minimumHitTarget)
        }
        .buttonStyle(SettingsHoverButtonStyle(hoverFill: LibraryTokens.rowHover))
        .accessibilityValue(viewModel.detailsExpanded ? "Expanded" : "Collapsed")
        .help(disclosureTooltip)
        .accessibilityIdentifier("transcripted.settings.search.folders-toggle")
    }

    private var disclosureTooltip: String {
        guard viewModel.snapshot != nil, viewModel.snapshotLoadErrorMessage == nil else {
            return "Browse searchable files, capture folders, and Terminal CLI"
        }
        let searchable = viewModel.totalSearchableFileCount
        let skipped = viewModel.filteredSkippedFiles.count
        let searchableWord = searchable == 1 ? "searchable file" : "searchable files"
        if skipped > 0 {
            return "\(searchable) \(searchableWord) · \(skipped) skipped"
        }
        return "\(searchable) \(searchableWord)"
    }

    private func snapshotLoadErrorRow(_ message: String) -> some View {
        HStack(spacing: 8) {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(LibraryTokens.meta)
                .foregroundStyle(LibraryTokens.attention)
            Spacer(minLength: 8)
            Button(viewModel.isLoadingSnapshot ? "Trying again…" : "Try again") {
                viewModel.reloadSnapshot()
            }
            .buttonStyle(.transcriptedQuiet)
            .disabled(viewModel.isLoadingSnapshot)
            .accessibilityIdentifier("transcripted.settings.search.inspect-retry")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    // MARK: - Tab header

    private var tabHeader: some View {
        let hasIndex = viewModel.snapshot != nil && viewModel.snapshotLoadErrorMessage == nil
        return HStack(alignment: .center, spacing: 6) {
            HStack(spacing: 4) {
                tabButton(
                    tab: .searchable,
                    title: "Searchable",
                    count: hasIndex ? viewModel.filteredSearchableFiles.count : nil
                )
                tabButton(
                    tab: .skipped,
                    title: "Skipped",
                    count: hasIndex ? viewModel.filteredSkippedFiles.count : nil
                )
                tabButton(
                    tab: .folders,
                    title: "Folders",
                    count: viewModel.folders.isEmpty ? nil : viewModel.folders.count
                )
            }

            Spacer(minLength: 8)

            Button {
                viewModel.refreshAll()
            } label: {
                Label(viewModel.isIndexing ? "Updating" : "Check", systemImage: "arrow.clockwise")
                    .font(LibraryTokens.meta)
            }
            .buttonStyle(.transcriptedQuiet)
            .disabled(!hasIndex || viewModel.isIndexing || viewModel.isLoadingSnapshot)
            .help(viewModel.isIndexing ? "Updating…" : "Check for new files")
            .accessibilityLabel(viewModel.isIndexing ? "Updating files" : "Check for new files")
            .accessibilityIdentifier("transcripted.settings.search.refresh")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private func tabButton(tab: SearchSettingsViewModel.FileListTab, title: String, count: Int?) -> some View {
        let selected = viewModel.selectedFileTab == tab
        return Button {
            viewModel.selectFileTab(tab)
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .font(LibraryTokens.meta.weight(.medium))
                    .foregroundStyle(selected ? LibraryTokens.ink : LibraryTokens.ink2)
                if let count {
                    Text("(\(count))")
                        .font(LibraryTokens.meta)
                        .monospacedDigit()
                        .foregroundStyle(LibraryTokens.ink3)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous)
                    .fill(selected ? LibraryTokens.rowHover : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("transcripted.settings.search.files-tab.\(tab.rawValue)")
    }

    @ViewBuilder
    private var filterBar: some View {
        let hasItems = viewModel.selectedFileTab == .searchable
            ? viewModel.totalSearchableFileCount > 8 || !viewModel.fileSearchQuery.isEmpty
            : viewModel.filteredSkippedFiles.count > 8 || !viewModel.fileSearchQuery.isEmpty
        if hasItems {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(DesignTokens.IconSize.glyph.font())
                    .foregroundStyle(LibraryTokens.ink3)
                    .accessibilityHidden(true)

                TextField("Filter files…", text: $viewModel.fileSearchQuery)
                    .textFieldStyle(.plain)
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink)
                    .accessibilityIdentifier("transcripted.settings.search.files-filter")

                if !viewModel.fileSearchQuery.isEmpty {
                    Button {
                        viewModel.fileSearchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(DesignTokens.IconSize.glyph.font())
                            .foregroundStyle(LibraryTokens.ink3)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear filter")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)

            Divider()
                .foregroundStyle(LibraryTokens.hairline)
        }
    }

    // MARK: - Searchable files

    @ViewBuilder
    private var searchableList: some View {
        let rows = viewModel.visibleSearchableFiles
        if rows.isEmpty {
            let emptyMessage: String = {
                if !viewModel.fileSearchQuery.isEmpty {
                    return "No matching files."
                }
                if viewModel.allSourcesDisabled {
                    return "All sources are off."
                }
                return "No searchable files yet."
            }()
            Text(emptyMessage)
                .font(LibraryTokens.meta)
                .foregroundStyle(LibraryTokens.ink3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
        } else {
            let showStatus = viewModel.isSmarterSearchReady || viewModel.isIndexing
            LazyVStack(spacing: 0) {
                ForEach(rows) { file in
                    searchableRow(file, showStatus: showStatus, showsDivider: file.id != rows.last?.id || viewModel.hasMoreSearchableFiles)
                }
                if viewModel.hasMoreSearchableFiles {
                    showMoreRow(remaining: viewModel.filteredSearchableFiles.count - rows.count)
                }
            }
        }
    }

    private func searchableRow(_ file: SearchIndexFile, showStatus: Bool, showsDivider: Bool) -> some View {
        let status = SearchSettingsCopy.fileStatusLabel(for: file, smarterSearchOn: showStatus)
        return VStack(spacing: 0) {
            Button {
                viewModel.openFile(at: file.path)
            } label: {
                HStack(spacing: 10) {
                    Circle()
                        .fill(streamColor(for: file.kind))
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)

                    Text(file.title)
                        .font(LibraryTokens.body)
                        .foregroundStyle(LibraryTokens.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 8)

                    Text(file.detail)
                        .font(LibraryTokens.meta)
                        .monospacedDigit()
                        .foregroundStyle(LibraryTokens.ink3)
                        .lineLimit(1)

                    if let status {
                        Text(status)
                            .font(LibraryTokens.meta)
                            .foregroundStyle(status == "Ready" ? LibraryTokens.ink2 : LibraryTokens.ink3)
                            .frame(minWidth: 78, alignment: .trailing)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(minHeight: LibraryTokens.minimumHitTarget)
            }
            .buttonStyle(SettingsHoverButtonStyle(hoverFill: LibraryTokens.rowHover))
            .accessibilityLabel(status.map { "\(file.title), \(file.detail), \($0)" } ?? "\(file.title), \(file.detail)")
            .contextMenu {
                Button("Open Markdown") {
                    viewModel.openFile(at: file.path)
                }
                Button("Show in Finder") {
                    viewModel.revealInFinder(at: file.path)
                }
            }

            if showsDivider {
                Divider()
                    .foregroundStyle(LibraryTokens.hairline)
                    .padding(.leading, 30)
            }
        }
    }

    // MARK: - Skipped files

    @ViewBuilder
    private var skippedList: some View {
        let rows = viewModel.visibleSkippedFiles
        if rows.isEmpty {
            let emptyMessage: String = {
                if !viewModel.fileSearchQuery.isEmpty {
                    return "No matching skipped files."
                }
                if viewModel.allSourcesDisabled {
                    return "All sources are off."
                }
                return "Nothing skipped — every file in your folders is searchable."
            }()
            Text(emptyMessage)
                .font(LibraryTokens.meta)
                .foregroundStyle(LibraryTokens.ink3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
        } else {
            LazyVStack(spacing: 0) {
                ForEach(rows) { file in
                    skippedRow(file, showsDivider: file.id != rows.last?.id || viewModel.hasMoreSkippedFiles)
                }
                if viewModel.hasMoreSkippedFiles {
                    showMoreRow(remaining: viewModel.filteredSkippedFiles.count - rows.count)
                }
            }
        }
    }

    private func skippedRow(_ file: SearchIndexSkippedFile, showsDivider: Bool) -> some View {
        VStack(spacing: 0) {
            Button {
                viewModel.revealInFinder(at: file.path)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Circle()
                        .fill(file.actionable ? LibraryTokens.attention : LibraryTokens.ink3)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)

                    Text(file.displayName)
                        .font(LibraryTokens.body)
                        .foregroundStyle(LibraryTokens.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 8)

                    Text(file.reason)
                        .font(LibraryTokens.meta)
                        .foregroundStyle(file.actionable ? LibraryTokens.attention : LibraryTokens.ink2)
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(minHeight: LibraryTokens.minimumHitTarget)
            }
            .buttonStyle(SettingsHoverButtonStyle(hoverFill: LibraryTokens.rowHover))
            .accessibilityLabel("\(file.displayName), skipped: \(file.reason)")
            .contextMenu {
                Button("Show in Finder") {
                    viewModel.revealInFinder(at: file.path)
                }
            }

            if showsDivider {
                Divider()
                    .foregroundStyle(LibraryTokens.hairline)
                    .padding(.leading, 30)
            }
        }
    }

    // MARK: - Folders tab

    private var foldersList: some View {
        VStack(spacing: 0) {
            ForEach(viewModel.folders) { folder in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(folder.label)
                            .font(LibraryTokens.meta.weight(.medium))
                            .foregroundStyle(LibraryTokens.ink)
                        Text(SearchSettingsCopy.abbreviatedPath(folder.path))
                            .textRole(.small)
                            .monospaced()
                            .foregroundStyle(LibraryTokens.ink3)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: 8)

                    Button("Show") {
                        viewModel.revealInFinder(at: folder.path)
                    }
                    .buttonStyle(.transcriptedQuiet)
                    .accessibilityLabel("Show \(folder.label) in Finder")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)

                Divider()
                    .foregroundStyle(LibraryTokens.hairline)
                    .padding(.leading, 14)
            }

            HStack {
                Spacer()
                SettingsInlineActionButton(
                    title: copiedFolderPaths ? "Copied" : "Copy folder paths",
                    symbolName: copiedFolderPaths ? "checkmark" : "doc.on.doc",
                    automationIdentifier: "transcripted.settings.agent.copy-folder-paths"
                ) {
                    ActivationTelemetry.trackAgentPromptAction(
                        promptKind: .folderPaths,
                        actionKind: .copied,
                        agentTarget: .fallbackFolder,
                        surface: .agentSettings
                    )
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(AgentConnectionGuide.folderPathsText, forType: .string)
                    copiedFolderPaths = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        copiedFolderPaths = false
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }

    private func showMoreRow(remaining: Int) -> some View {
        HStack {
            Spacer()
            Button("Show more (\(remaining) left)") {
                viewModel.loadMoreFiles()
            }
            .buttonStyle(.transcriptedQuiet)
            .accessibilityIdentifier("transcripted.settings.search.files.show-more")
            Spacer()
        }
        .padding(.vertical, 8)
    }

    private func streamColor(for kind: String) -> Color {
        switch kind {
        case "meeting": return LibraryTokens.meetingsStream
        case "dictation": return LibraryTokens.dictationStream
        case "writing": return LibraryTokens.writingStream
        default: return LibraryTokens.ink3
        }
    }
}
