import AppKit
import SwiftUI

/// "What agents can see": one card per source
/// with its include toggle, how many items agents can search, the dates they
/// cover, and Show files. Counts and ranges come from the search index
/// snapshot the page already loads, so opening the page scans nothing new.
struct AgentSourcesSection: View {
    @ObservedObject var viewModel: SearchSettingsViewModel
    @AppStorage(NotchIslandPreferences.sharesLiveTranscriptKey) private var liveSharingID: String?

    @AppStorage(NotchIslandPreferences.showsLiveTranscriptKey) private var captionsEnabled = false

    private var snapshotLoaded: Bool { viewModel.snapshot != nil }
    private var indexUnreadable: Bool { viewModel.snapshot == nil && viewModel.snapshotLoadErrorMessage != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: AgentsPageLayout.labelToCard) {
            LibrarySectionLabel(text: "What agents can see", trailing: viewModel.filteredSourcesBadge)

            Grid(alignment: .topLeading, horizontalSpacing: AgentsPageLayout.cardGap, verticalSpacing: AgentsPageLayout.cardGap) {
                GridRow {
                    meetingsCard
                    liveMeetingCard
                }
                GridRow {
                    dictationsCard
                    writingCard
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            writingFollowUp
        }
    }

    // MARK: - Cards

    private var meetingsCard: some View {
        SourceCard(
            title: "Recorded Meetings",
            dotColor: LibraryTokens.meetingsStream,
            content: presentation(.meetings, enabled: viewModel.sources.meetings, facts: viewModel.meetingFacts),
            isOn: Binding(
                get: { viewModel.sources.meetings },
                set: { viewModel.setMeetingsEnabled($0) }
            ),
            toggleEnabled: viewModel.hasLoadedSources,
            toggleIdentifier: "transcripted.settings.search.source.meetings",
            showsFilesAction: viewModel.folderPath(for: .meetings) != nil && viewModel.meetingFileCount > 0,
            showFilesIdentifier: "transcripted.settings.agent.source.meetings.show-files",
            help: SearchSettingsCopy.meetingsHelp(
                enabled: viewModel.sources.meetings,
                fileCount: viewModel.meetingFileCount,
                hasLoadedSnapshot: snapshotLoaded
            ),
            onShowFiles: { viewModel.showFiles(for: .meetings) }
        )
    }

    private var liveMeetingCard: some View {
        let sharing = captionsEnabled && liveSharingID.flatMap(UUID.init(uuidString:)) != nil
        let caption = captionsEnabled
            ? "Agents may send live words to their provider, even for calls you discard."
            : "First turn on Real-time meeting transcription in Settings → Advanced → Meeting recording options."
        return SourceCard(
            title: "Live Meeting",
            dotColor: LibraryTokens.meetingsStream,
            content: .init(headline: sharing ? "On" : "Off", caption: caption),
            isOn: Binding(
                get: { sharing },
                set: { NotchIslandPreferences.setSharesLiveTranscript($0) }
            ),
            toggleEnabled: captionsEnabled,
            toggleIdentifier: "transcripted.settings.agent.source.live-meeting",
            toggleLabel: "Allow connected agents to read live meetings",
            showsFilesAction: false,
            showFilesIdentifier: "",
            help: "Turning off Live Meeting stops new reads. It can’t take back words already sent.",
            onShowFiles: {}
        )
    }

    private var dictationsCard: some View {
        SourceCard(
            title: "Dictations",
            dotColor: LibraryTokens.dictationStream,
            content: presentation(.dictations, enabled: viewModel.sources.dictations, facts: viewModel.dictationFacts),
            isOn: Binding(
                get: { viewModel.sources.dictations },
                set: { viewModel.setDictationsEnabled($0) }
            ),
            toggleEnabled: viewModel.hasLoadedSources,
            toggleIdentifier: "transcripted.settings.search.source.dictations",
            showsFilesAction: viewModel.folderPath(for: .dictations) != nil && viewModel.dictationDayCount > 0,
            showFilesIdentifier: "transcripted.settings.agent.source.dictations.show-files",
            help: SearchSettingsCopy.dictationsHelp(
                enabled: viewModel.sources.dictations,
                dayCount: viewModel.dictationDayCount,
                hasLoadedSnapshot: snapshotLoaded
            ),
            onShowFiles: { viewModel.showFiles(for: .dictations) }
        )
    }

    /// Writing stays opt-in: with no saved days and capture off the switch
    /// reads off, and turning it on asks first (`confirmingWritingOptIn`).
    private var writingCard: some View {
        let capturing = viewModel.writingCaptureEnabled
        let searchOn = capturing ? viewModel.sources.writing : (viewModel.sources.writing && viewModel.writingDayCount > 0)
        return SourceCard(
            title: "Writing",
            dotColor: LibraryTokens.writingStream,
            content: presentation(.writing, enabled: searchOn, facts: viewModel.writingFacts),
            isOn: Binding(
                get: { searchOn },
                set: { viewModel.setWritingEnabled($0) }
            ),
            toggleEnabled: viewModel.hasLoadedSources,
            toggleIdentifier: "transcripted.settings.search.source.writing",
            showsFilesAction: viewModel.folderPath(for: .writing) != nil && viewModel.writingDayCount > 0,
            showFilesIdentifier: "transcripted.settings.agent.source.writing.show-files",
            help: SearchSettingsCopy.writingHelp(
                searchEnabled: viewModel.sources.writing,
                captureEnabled: capturing,
                isPaused: viewModel.writingCardModel.isPaused,
                pauseResumeTime: viewModel.writingCardModel.pauseResumeTimeText,
                dayCount: viewModel.writingDayCount,
                pickedAppCount: capturing && viewModel.writingCardModel.scopeMode == .picked
                    ? viewModel.writingCardModel.pickedBundleIdentifiers.count
                    : nil
            ),
            onShowFiles: { viewModel.showFiles(for: .writing) }
        )
    }

    private func presentation(
        _ kind: AgentSourcePresentation.Kind,
        enabled: Bool,
        facts: AgentSourcePresentation.Facts
    ) -> AgentSourcePresentation.Card {
        if indexUnreadable {
            return AgentSourcePresentation.Card(headline: "–", caption: "Couldn't read the search index")
        }
        return AgentSourcePresentation.card(
            kind: kind,
            enabled: enabled,
            hasLoaded: snapshotLoaded,
            facts: facts,
            captureEnabled: viewModel.writingCaptureEnabled
        )
    }

    // MARK: - Writing follow-up

    /// Under the cards: Writing's capture controls once it is on, or its
    /// consent, deleting and delete-failed notices while it isn't.
    @ViewBuilder
    private var writingFollowUp: some View {
        if viewModel.writingCaptureEnabled {
            SettingsCard {
                WritingCaptureEnabledRow(
                    viewModel: viewModel,
                    model: viewModel.writingCardModel,
                    onStopKeepFiles: { viewModel.stopWritingCaptureKeepFiles() },
                    onStopAndDelete: { viewModel.stopWritingCaptureAndDeleteFiles() }
                )
            }
        } else if viewModel.confirmingWritingOptIn || viewModel.isDeletingWriting || viewModel.writingDeleteFailed {
            SettingsCard {
                VStack(alignment: .leading, spacing: AgentsPageLayout.labelToCard) {
                    if viewModel.confirmingWritingOptIn { optInConsent }
                    if viewModel.isDeletingWriting { deletingNotice }
                    else if viewModel.writingDeleteFailed { deleteFailedNotice }
                }
                .padding(.horizontal, AgentsPageLayout.rowHorizontal)
                .padding(.vertical, AgentsPageLayout.rowVertical)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var optInConsent: some View {
        VStack(alignment: .leading, spacing: AgentsPageLayout.labelToCard) {
            Text(SearchSettingsCopy.writingConsentMessage)
                .font(LibraryTokens.meta)
                .foregroundStyle(LibraryTokens.ink2)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: AgentsPageLayout.labelToCard) {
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
    }

    private var deletingNotice: some View {
        HStack(spacing: AgentsPageLayout.labelToCard) {
            ProgressView()
                .controlSize(.small)
            Text("Deleting saved writing…")
                .font(LibraryTokens.meta)
                .foregroundStyle(LibraryTokens.ink2)
        }
    }

    private var deleteFailedNotice: some View {
        VStack(alignment: .leading, spacing: AgentsPageLayout.labelToCard) {
            Label(
                "Some saved writing files couldn't be deleted. Try again or check the writing folder.",
                systemImage: "exclamationmark.triangle.fill"
            )
            .font(LibraryTokens.meta)
            .foregroundStyle(LibraryTokens.attention)
            .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: AgentsPageLayout.labelToCard) {
                Button("Try again") {
                    viewModel.stopWritingCaptureAndDeleteFiles()
                }
                .buttonStyle(.transcriptedSecondary)
                .controlSize(.small)
                .accessibilityIdentifier("transcripted.settings.agent.writing-capture.delete-retry")

                Button("Open folder") {
                    viewModel.showFiles(for: .writing)
                }
                .buttonStyle(.transcriptedQuiet)
                .controlSize(.small)
            }
        }
    }
}

/// One source's card: dot and name, the include switch, the big count, what it
/// covers, and Show files. The dot is the stream's existing mark.
private struct SourceCard: View {
    let title: String
    let dotColor: Color
    let content: AgentSourcePresentation.Card
    @Binding var isOn: Bool
    let toggleEnabled: Bool
    let toggleIdentifier: String
    var toggleLabel: String? = nil
    let showsFilesAction: Bool
    let showFilesIdentifier: String
    let help: String
    let onShowFiles: () -> Void

    var body: some View {
        SettingsCard {
            VStack(alignment: .leading, spacing: AgentsPageLayout.lineGap) {
                HStack(spacing: AgentsPageLayout.chipHorizontal) {
                    Circle()
                        .fill(dotColor.opacity(isOn ? 1 : 0.35))
                        .frame(width: AgentsPageLayout.dotSize, height: AgentsPageLayout.dotSize)
                        .accessibilityHidden(true)

                    Text(title)
                        .font(LibraryTokens.rowTitle)
                        .foregroundStyle(LibraryTokens.ink)

                    Spacer(minLength: AgentsPageLayout.chipHorizontal)

                    Toggle(title, isOn: $isOn)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(!toggleEnabled)
                        .accessibilityLabel(toggleLabel ?? "Include \(title) in AI search")
                        .accessibilityIdentifier(toggleIdentifier)
                }

                Text(content.headline)
                    .font(TextRole.heading.font())
                    .monospacedDigit()
                    .foregroundStyle(isOn ? LibraryTokens.ink : LibraryTokens.ink3)
                    .padding(.top, AgentsPageLayout.chipHorizontal)

                Text(content.caption)
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink2)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 0)

                if showsFilesAction {
                    Button(action: onShowFiles) {
                        Label("Show files", systemImage: "folder")
                            .labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(.transcriptedQuiet)
                    .controlSize(.small)
                    .padding(.leading, -6)
                    .padding(.top, AgentsPageLayout.chipHorizontal)
                    .accessibilityIdentifier(showFilesIdentifier)
                }
            }
            .padding(AgentsPageLayout.cardPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .help(help)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
