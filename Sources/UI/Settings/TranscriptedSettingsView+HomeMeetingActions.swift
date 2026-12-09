import AppKit
import Observation
import SwiftUI
import TranscriptedCore
import UniformTypeIdentifiers

extension TranscriptedSettingsView {
    // MARK: - Transcribe again in…

    /// The ⋯ menu's language submenu for a meeting auto-detect got wrong:
    /// Auto-detect, then every language (`explicitLanguages`, Whisper only).
    /// `onPick` re-runs the saved audio in that language; the Settings
    /// default is left alone.
    func retranscribeInLanguageMenuItem(
        title: String,
        symbolName: String,
        languageModel: TranscriptionModelChoice,
        onPick: @escaping (TranscriptionLanguageSelection) -> Void
    ) -> HomeRowMenuItem {
        let isEnabled = RecentMeetingRetranscriptionMenuActionPolicy.isEnabled(
            globalUnavailableReason: savedMeetingRetranscriptionUnavailableReason
        )
        // A menu drawn before a model switch can still offer a language the
        // new model can't use; say why it can't run instead of the generic
        // "files in use" alert.
        func pick(_ selection: TranscriptionLanguageSelection) {
            if case .explicit(let code) = selection, !sttRouter.selectedModel.supportsLanguage(code) {
                presentHomeActionFailure(
                    title: "Could not re-transcribe meeting",
                    message: TranscriptionLanguagePreferences.modelGuidance(forLanguage: code),
                    retry: { pick(selection) }
                )
                return
            }
            onPick(selection)
        }
        let lines: () -> [HomeRowMenuItem] = {
            MeetingLanguageMenu.items(for: languageModel).map { language in
                HomeRowMenuItem(title: language.title, symbolName: "", isEnabled: isEnabled) {
                    guard let selection = TranscriptionLanguageSelection(rawValue: language.code) else { return }
                    pick(selection)
                }
            }
        }
        return HomeRowMenuItem(
            title: title,
            symbolName: symbolName,
            isEnabled: isEnabled,
            automationIdentifier: "transcripted.home.meeting.retranscribe-language",
            toolTip: languageModel.supportsMeetingLanguageChoice
                ? nil : "Choose Whisper or Cohere in Settings to pick a specific language.",
            submenu: lines
        ) {
            // A VoiceOver row action has no ⋯ menu to hang off: show the
            // same languages where the pointer is.
            // Next runloop turn, so VoiceOver's action returns before the
            // menu's tracking loop starts.
            DispatchQueue.main.async {
                HomeRowMoreMenuButton.submenu(lines()).popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
            }
        }
    }

    // MARK: - Home root alert

    /// The Home surface drives two independent confirmation/failure alerts
    /// (`homeDeleteConfirmation`, `homeDeleteFailure`).
    /// They are presented through a *single* `.alert(item:)` because SwiftUI
    /// shadows all but the last when several legacy `.alert(item:)` are stacked
    /// on one view — that is what silently broke the meeting-delete confirmation.
    enum RootAlert: Identifiable {
        case deleteConfirmation(HomeDeleteConfirmation)
        case deleteFailure(HomeDeleteFailure)

        var id: String {
            switch self {
            case .deleteConfirmation(let confirmation): return "delete-confirmation-\(confirmation.id)"
            case .deleteFailure(let failure): return "delete-failure-\(failure.id)"
            }
        }
    }

    /// Snapshot of which Home alert states are currently set, fed to
    /// `HomeRootAlertPolicy` so presentation priority and dismissal stay in sync.
    private var rootAlertStates: HomeRootAlertStates {
        HomeRootAlertStates(
            hasDeleteConfirmation: homeDeleteConfirmation != nil,
            hasDeleteFailure: homeDeleteFailure != nil
        )
    }

    /// Whichever Home alert should present, in `HomeRootAlertPolicy` priority order.
    private var activeRootAlert: RootAlert? {
        switch HomeRootAlertPolicy.activeSlot(rootAlertStates) {
        case .deleteConfirmation: return homeDeleteConfirmation.map(RootAlert.deleteConfirmation)
        case .deleteFailure: return homeDeleteFailure.map(RootAlert.deleteFailure)
        case .none: return nil
        }
    }

    /// Binds the single alert presenter to the two underlying states. On
    /// dismissal it clears only the alert being dismissed, not both: a
    /// confirm action can set a follow-up alert (e.g. a delete failure) before
    /// SwiftUI writes nil, and clearing everything would wipe it before it can
    /// present. Call sites keep setting their own `@State` directly.
    var rootAlertBinding: Binding<RootAlert?> {
        Binding(
            get: { activeRootAlert },
            set: { newValue in
                guard newValue == nil else { return }
                switch activeRootAlert {
                case .deleteConfirmation: homeDeleteConfirmation = nil
                case .deleteFailure: homeDeleteFailure = nil
                case .none: break
                }
            }
        )
    }

    /// Rename lives in the row's ⋯ menu (`HomeMeetingRenameAffordance`) instead
    /// of an inline editable title: click-to-edit fired too easily while
    /// reading a transcript. Tracking stays in `renameMeetingPreview`.
    func promptRenameMeeting(_ item: RecentMeetingItem) {
        let alert = NSAlert()
        alert.messageText = HomeMeetingRenameAffordance.help
        alert.informativeText = "Renames the saved transcript and its audio."
        alert.addButton(withTitle: HomeMeetingRenameAffordance.title)
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.stringValue = item.displayTitle
        field.placeholderString = "Meeting title"
        field.setAccessibilityLabel("Meeting title")
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        guard alert.runModal() == .alertFirstButtonReturn,
              let newTitle = HomeMeetingTitleEditPolicy.titleToCommit(
                  draft: field.stringValue,
                  currentTitle: item.displayTitle
              )
        else { return }

        // The expanded preview may be absent or belong to another row; the item
        // carries everything the rename needs.
        let preview = (homeExpandedMeetingPreview?.id == item.id
            ? homeExpandedMeetingPreview
            : nil) ?? HomeMeetingPreview(item: item, markdown: "")
        renameMeetingPreview(preview, to: newTitle)
    }

    private func renameMeetingPreview(_ preview: HomeMeetingPreview, to rawTitle: String) {
        trackSettingsAction("rename_recent_meeting", page: .home)

        let sourceURL = preview.transcriptURL
        let attachmentID = preview.audio?.id

        let renameTask = Task.detached(
            priority: .userInitiated
        ) { () throws -> (HomeMeetingRenameResult, MeetingAudioAttachment?) in
            if let attachmentID {
                await MainActor.run {
                    MeetingAudioPlayback.shared.stopIfActive(attachmentIDs: [attachmentID])
                }
            }
            let result = try HomeMeetingRename.rename(transcriptAt: sourceURL, to: rawTitle)
            // Finding the renamed audio lists folders and can read the
            // recovery records, so it stays off the main thread too.
            return (result, MeetingAudioArchiveResolver.attachment(forTranscript: result.transcriptURL))
        }

        Task { @MainActor in
            do {
                let (result, audio) = try await renameTask.value
                if homeMeetingOpenState.isOpen(preview.id, expandedID: homeExpandedMeetingID)
                    || homeExpandedMeetingPreview?.id == preview.id {
                    // Base the update on the loaded preview when it arrived
                    // meanwhile (keeps the transcript body); fall back to the
                    // rename's own preview otherwise.
                    let base = (homeExpandedMeetingPreview?.id == preview.id
                        ? homeExpandedMeetingPreview
                        : nil) ?? preview
                    homeExpandedMeetingPreview = base.updatingAfterRename(
                        transcriptURL: result.transcriptURL,
                        title: result.title,
                        audio: audio
                    )
                    // The expansion is keyed by the row id (transcript path),
                    // which the rename just changed. Follow it as the same
                    // card: open, with its transcript reveal and Show all,
                    // and the old row stays open until the list refreshes.
                    let renamedID = result.transcriptURL.path
                    if let openID = homeExpandedMeetingID {
                        homeMeetingOpenState.followRename(from: openID, to: renamedID)
                    }
                    homeExpandedMeetingID = renamedID
                }
                refreshRecentCaptures(isLibraryChange: true)
            } catch HomeMeetingRenameError.emptyTitle {
                // Empty title is treated as a cancelled edit — leave everything untouched.
            } catch HomeMeetingRenameError.artifactRecoveryRequired(let notice) {
                refreshRecentCaptures(isLibraryChange: true)
                presentMeetingArtifactRecovery([notice])
            } catch {
                refreshRecentCaptures(isLibraryChange: true)
                presentHomeActionFailure(
                    title: "Could not rename meeting",
                    message: HomeActionFailureCopy.renameFailureMessage(for: error),
                    details: error.localizedDescription,
                    retry: {
                        renameMeetingPreview(preview, to: rawTitle)
                    }
                )
            }
        }
    }

    /// Stars or unstars a saved meeting (its ⋯ menu or the opened card's
    /// header). The star lives in the transcript's frontmatter; the silent
    /// refresh rereads it (keeping the loaded pages and the open card), so
    /// the row, the Starred filter and retention all agree with the file.
    func toggleMeetingStar(_ item: RecentMeetingItem) {
        let starred = !item.isStarred
        trackSettingsAction(starred ? "star_meeting" : "unstar_meeting", page: .home)
        let transcriptURL = item.transcriptURL
        let starTask = Task.detached(priority: .userInitiated) {
            guard let captureID = item.captureID else { throw MeetingStarError.identityUnresolved }
            try MeetingStarFrontmatter.setStarred(starred, transcriptAt: transcriptURL,
                expectedCaptureID: captureID,
                authorizedDirectory: { MeetingStoragePaths.speakerReviewTranscriptsFolder })
        }
        Task { @MainActor in
            do {
                try await starTask.value
                homeViewModel.refreshAfterCaptureArtifactsChanged()
            } catch {
                homeViewModel.refreshAfterCaptureArtifactsChanged()
                presentHomeDeleteFailure(
                    title: starred ? "Could not star meeting" : "Could not unstar meeting",
                    error: error,
                    retry: { toggleMeetingStar(item) }
                )
            }
        }
    }

    /// Applies the staged inline/batch picker result. Transcript-local rows are
    /// rewritten together in one file write; saved identities continue through
    /// the canonical transactional global rename/merge service.
    var homeKnownPeopleOptions: [SpeakerNameChoice] {
        HomeKnownPeopleDirectoryCache.shared.entry(for: speakerPeopleModel).options
    }

    var homeKnownPeopleByLowercasedName: [String: SpeakerNameChoice] {
        HomeKnownPeopleDirectoryCache.shared.entry(for: speakerPeopleModel).byLowercasedName
    }

    var homeSavedSpeakerIDs: Set<UUID> {
        speakerPeopleModel.savedSpeakerIDs
    }

    func reloadExpandedMeetingPreview(_ preview: HomeMeetingPreview) {
        // A rename can finish after the user has collapsed this meeting or
        // opened another one. Do not cancel that newer preview's load task.
        guard homeExpandedMeetingPreview?.id == preview.id else { return }
        homeMeetingPreviewLoadTask?.cancel()
        homeMeetingPreviewLoadTask = Task { @MainActor in
            let readResult = await Self.readMeetingMarkdown(at: preview.transcriptURL)
            guard !Task.isCancelled,
                  homeExpandedMeetingPreview?.id == preview.id else { return }
            switch readResult {
            case .success(let markdown, let content, let timed):
                homeExpandedMeetingPreview = preview.updatingMarkdown(markdown, content: content, timed: timed)
            case .failure(let message):
                homeExpandedMeetingPreview = preview.updatingMarkdown("", readError: message)
            }
        }
    }

    /// Opens a failed meeting in place, or closes it when it is the open
    /// one. It shares the saved rows' open slot, so opening it closes a saved
    /// card the same way opening another saved row does (playback goes on).
    func toggleHomeFailedMeetingExpansion(_ item: MeetingSessionController.FailedMeetingItem) {
        let key = MeetingsPageOpenState.failedMeetingKey(item.id)
        guard MeetingsPageOpenState.nextOpenID(current: homeExpandedMeetingID, tapped: key) != nil else {
            collapseHomeMeetingExpansion(stopsPlayback: false)
            return
        }
        homeMeetingPreviewLoadTask?.cancel()
        homeExpandedMeetingPreview = nil
        withAnimation(Self.homeRowAnimation) {
            homeMeetingOpenState.sync(openID: key)
            homeExpandedMeetingID = key
        }
    }

    func failedMeetingAudioAttachment(
        for item: MeetingSessionController.FailedMeetingItem
    ) -> MeetingAudioAttachment? {
        MeetingAudioAttachment.retainedAudio(urls: item.audioURLs)
    }

    func revealFailedMeetingAudio(_ item: MeetingSessionController.FailedMeetingItem) {
        revealOwnFile(
            candidateURLs: HomeMeetingRowActionTargets.audioRevealURLs(audioURLs: item.audioURLs),
            failureTitle: "Could not show audio",
            failureMessage: "Transcripted couldn't find this meeting's audio on disk. It may have been moved or already deleted."
        )
    }

    func requestClearFailedMeeting(_ item: MeetingSessionController.FailedMeetingItem) {
        trackSettingsAction("home_delete_failed_meeting_request", page: .home)
        let presentation = HomeDeleteConfirmationPolicy.failedMeeting
        homeDeleteConfirmation = HomeDeleteConfirmation(
            title: presentation.title,
            message: presentation.message,
            confirmTitle: presentation.confirmTitle
        ) {
            trackSettingsAction("home_delete_failed_meeting_confirm", page: .home)
            clearFailedMeeting(item)
        }
    }

    private func clearFailedMeeting(_ item: MeetingSessionController.FailedMeetingItem) {
        if let audio = failedMeetingAudioAttachment(for: item),
           MeetingAudioPlayback.shared.isActive(audio) {
            MeetingAudioPlayback.shared.stop()
        }

        let didClear = meetingSession.deleteFailedMeeting(id: item.id)

        if !didClear {
            presentHomeActionFailure(
                title: "Could not delete failed meeting",
                message: "Transcripted couldn't remove this meeting. Check that your capture folder is available, then try again.",
                retry: {
                    clearFailedMeeting(item)
                }
            )
        } else {
            // The deleted meeting was the open one: nothing is open now.
            if homeExpandedMeetingID == MeetingsPageOpenState.failedMeetingKey(item.id) {
                collapseHomeMeetingExpansion(stopsPlayback: false)
            }
            ActivationTelemetry.trackWorkflowAbandoned(
                workflowKind: HomeFailedMeetingCleanupTelemetry.workflowKind,
                stage: HomeFailedMeetingCleanupTelemetry.stage,
                reasonKind: HomeFailedMeetingCleanupTelemetry.reasonKind,
                surface: .home,
                priorReadyState: HomeFailedMeetingCleanupTelemetry.priorReadyState(canRetry: canRetryFailedMeetings)
            )
        }
    }

    /// Reveals an app-owned capture artifact in Finder, tolerant to the file
    /// having moved since the row was scanned (transcript restyle/rename,
    /// WAV→M4A audio recompression). Never silently no-ops: if nothing on disk
    /// can be revealed it surfaces a failure alert instead of a dead click.
    @discardableResult
    func revealOwnFile(
        candidateURLs: [URL],
        failureTitle: String,
        failureMessage: String
    ) -> Bool {
        switch OwnFileResolver.resolveForReveal(candidateURLs: candidateURLs) {
        case .reveal(let urls):
            NSWorkspace.shared.activateFileViewerSelecting(urls)
            return true
        case .unavailable:
            presentHomeActionFailure(
                title: failureTitle,
                message: failureMessage,
                retry: {
                    revealOwnFile(
                        candidateURLs: candidateURLs,
                        failureTitle: failureTitle,
                        failureMessage: failureMessage
                    )
                }
            )
            return false
        }
    }

    /// Opens an app-owned capture artifact, tolerant to a stem-only rename
    /// (e.g. WAV→M4A) since the row was scanned. Requires a real file — it will
    /// not open an enclosing folder — and surfaces a failure alert instead of a
    /// silent no-op when nothing on disk backs the URL.
    @discardableResult
    func openOwnFile(
        candidateURLs: [URL],
        failureTitle: String,
        failureMessage: String,
        onComplete: @escaping (Bool) -> Void = { _ in }
    ) -> Bool {
        guard let url = OwnFileResolver.resolveExistingFile(candidateURLs: candidateURLs) else {
            presentHomeActionFailure(
                title: failureTitle,
                message: failureMessage,
                retry: {
                    _ = openOwnFile(
                        candidateURLs: candidateURLs,
                        failureTitle: failureTitle,
                        failureMessage: failureMessage,
                        onComplete: onComplete
                    )
                }
            )
            onComplete(false)
            return false
        }
        let didOpen = NSWorkspace.shared.open(url)
        onComplete(didOpen)
        return didOpen
    }

    func presentHomeDeleteFailure(
        title: String,
        error: Error,
        retry: @escaping () -> Void
    ) {
        presentHomeActionFailure(
            title: title,
            message: HomeActionFailureCopy.message(forFailureTitle: title),
            details: error.localizedDescription,
            retry: retry
        )
    }

    func handleMeetingArtifactRecoveryAlert(_ alert: MeetingArtifactRecoveryAlert) {
        // Consume before opening the modal so the explicit startup path and the
        // publisher path cannot present the same recovery state twice.
        meetingSession.clearArtifactRecoveryAlert(alert)
        switch alert {
        case .artifacts(let notices):
            presentMeetingArtifactRecovery(notices)
        case .journalUnavailable(let directory):
            presentMeetingArtifactJournalRecovery(directory)
        }
    }

    private func presentMeetingArtifactRecovery(_ notices: [MeetingArtifactRecoveryNotice]) {
        let candidateURLs = notices.flatMap { notice in
            [
                notice.sourceTranscriptURL,
                notice.targetTranscriptURL,
                MeetingArtifactRenamer.audioDirectoryURL(for: notice.sourceTranscriptURL),
                MeetingArtifactRenamer.audioDirectoryURL(for: notice.targetTranscriptURL),
            ]
        }
        let uniqueCandidateURLs = candidateURLs.reduce(into: [URL]()) { result, url in
            guard !result.contains(where: { $0.standardizedFileURL == url.standardizedFileURL }) else {
                return
            }
            result.append(url)
        }
        let count = notices.count
        presentHomeActionFailure(
            title: count == 1 ? "Meeting files need attention" : "\(count) meetings need attention",
            message: count == 1
                ? "Transcripted could not safely keep this meeting's transcript and audio together. Keep the highlighted items and avoid renaming this meeting again."
                : "Transcripted could not safely keep these meetings' transcripts and audio together. Keep the highlighted items and avoid renaming these meetings again.",
            retryTitle: "Show files",
            retry: {
                let existingURLs = uniqueCandidateURLs.filter {
                    FileManager.default.fileExists(atPath: $0.path)
                }
                let fallbackURL = notices.first?.sourceTranscriptURL.deletingLastPathComponent()
                    ?? MeetingStoragePaths.transcriptsFolder
                NSWorkspace.shared.activateFileViewerSelecting(
                    existingURLs.isEmpty ? [fallbackURL] : existingURLs
                )
            }
        )
    }

    private func presentMeetingArtifactJournalRecovery(_ directory: URL) {
        presentHomeActionFailure(
            title: "Meeting recovery needs attention",
            message: "Transcripted could not read a meeting recovery record, so it left your transcript and audio files unchanged. Avoid renaming saved meetings until this is resolved.",
            retryTitle: "Show files",
            retry: {
                NSWorkspace.shared.activateFileViewerSelecting([directory])
            }
        )
    }

    func presentHomeActionFailure(
        title: String,
        message: String,
        details: String? = nil,
        retryTitle: String = HomeActionFailureCopy.retryTitle,
        retry: @escaping () -> Void,
        playSound: Bool = true
    ) {
        if playSound {
            NSSound.beep()
        }
        // Defer to the next runloop turn so a failure raised synchronously inside
        // an alert's confirm action lands after that alert finishes dismissing.
        // SwiftUI won't present a second alert during the first one's dismissal,
        // and the shared binding clears the dismissed alert on the same turn.
        DispatchQueue.main.async {
            homeDeleteFailure = HomeDeleteFailure(
                title: title,
                message: message,
                retryTitle: retryTitle,
                details: details,
                retry: retry
            )
        }
    }

    func copyHomeFailureDetails(_ details: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(details, forType: .string)
    }

    /// Subtle "Copy Details" reveal shown under a failed settings-action status
    /// line. The raw error lives here, never inline in the status message; the
    /// action's own button (Set up / Remove / toggle) is the retry.
    @ViewBuilder
    func settingsFailureDetailsButton(_ details: String?) -> some View {
        if let details {
            Button(SettingsActionFailureCopy.detailsTitle) {
                copyHomeFailureDetails(details)
            }
            .buttonStyle(.link)
            .font(.caption)
        }
    }

    func retryFailedMeeting(_ item: MeetingSessionController.FailedMeetingItem) {
        let didStart = meetingSession.retryFailedMeeting(id: item.id)
        if !didStart {
            presentHomeActionFailure(
                title: "Could not retry meeting",
                message: failedMeetingRetryUnavailableReason
                    ?? "Transcripted could not start that retry. The saved audio may already be cleared.",
                retry: {
                    retryFailedMeeting(item)
                }
            )
        }
    }

    var homeAttentionIssues: [HomeAttentionIssue] {
        var issues: [HomeAttentionIssue] = []

        if !missingRequiredPermissions.isEmpty {
            issues.append(
                HomeAttentionIssue(
                    id: "permissions",
                    title: "Permissions need attention",
                    destination: .privacy
                )
            )
        }

        if !meetingSession.failedMeetings.isEmpty {
            let summary = HomeFailedMeetingInlinePresentation.attentionSummary(
                failureKinds: meetingSession.failedMeetings.map(\.failureKind)
            )
            issues.append(
                HomeAttentionIssue(
                    id: "failed-meetings",
                    title: summary.title,
                    destination: .failedMeetings
                )
            )
        }

        let reviewCount = speakerPeopleModel.reviewStack.voiceCount
        if reviewCount > 0 {
            issues.append(
                HomeAttentionIssue(
                    id: "speakers",
                    title: reviewCount == 1 ? "1 speaker needs a name" : "\(reviewCount) speakers need names",
                    destination: .speakers
                )
            )
        }

        let modelCard = FirstRunExperience.modelCard(
            for: sttRouter.modelDownloadState,
            model: effectiveTranscriptionModel,
            isLocallyInstalled: isLocalModelInstalled(effectiveTranscriptionModel)
        )
        if modelCard.tone == .failed {
            issues.append(
                HomeAttentionIssue(
                    id: "voice-model-failed",
                    title: "Voice model needs attention",
                    destination: .models
                )
            )
        }

        return issues
    }

    var homeMeetingDaySections: [HomeDaySection<HomeMeetingListItem>] {
        let query = homeMeetingSearchQuery
        let starredOnly = homeStarredOnly
        // While searching (or showing Starred), rows come from the
        // full-library search. Until its first pass lands, filter the loaded
        // slice so typing feels instant. Either way the current query and
        // Starred filter are re-applied, so a pass that finished for an older
        // query never shows rows that don't match.
        let searchResults = HomeMeetingSearchPaging.isActive(query: query, starredOnly: starredOnly)
            ? homeViewModel.meetingSearchResults
            : nil
        let savedSource = (searchResults
            ?? homeViewModel.meetingDaySections.flatMap { $0.items })
            .filter { !starredOnly || $0.isStarred }
        // This runs on every body pass of the window. With no query every row
        // matches, so skip building each row's date words; otherwise split the
        // query once instead of once per row.
        let tokens = HomeMeetingListFilter.tokens(in: query)
        let savedMeetings = (tokens.isEmpty
            ? savedSource
            : savedSource.filter {
                HomeMeetingListFilter.matches(
                    tokens: tokens,
                    haystack: HomeMeetingListFilter.haystack(for: HomeMeetingListFilter.searchFields(for: $0))
                )
            })
            .map(HomeMeetingListItem.saved)
        // Failed meetings can't be starred, so Starred hides them.
        let failedSource = starredOnly ? [] : meetingSession.failedMeetings
        let failedMeetings = (tokens.isEmpty
            ? failedSource
            : failedSource.filter {
                HomeMeetingListFilter.matches(
                    tokens: tokens,
                    haystack: HomeMeetingListFilter.haystack(for: Self.searchFields(for: $0))
                )
            })
            .map(HomeMeetingListItem.failed)
        let items = (savedMeetings + failedMeetings)
            .sorted { $0.date > $1.date }

        return HomeViewModel.groupByDay(items, dateForItem: \.date)
    }

    private static func searchFields(for meeting: MeetingSessionController.FailedMeetingItem) -> [String] {
        [
            meeting.title,
            meeting.detail,
            meeting.meta,
            HomeMeetingListFilter.dateSearchText(for: meeting.timestamp)
        ]
    }

    var canRetryFailedMeetings: Bool {
        failedMeetingRetryUnavailableReason == nil
    }

    func hasSpeakerReviewWork(for meeting: RecentMeetingItem) -> Bool {
        guard speakerPeopleModel.hasLoadedProfiles else {
            return meeting.speakerStatus.needsReview
        }
        return speakerPeopleModel.hasPendingReview(forTranscript: meeting.transcriptURL)
    }

    var failedMeetingRetryUnavailableReason: String? {
        if sttRouter.isRecording || sttRouter.isTranscribing {
            return "Wait for the current dictation to finish before retrying a failed meeting."
        }
        if meetingSession.isRecording {
            return "Stop the current recording before retrying a failed meeting."
        }
        if meetingSession.hasRuntimeDiagnosticsWork {
            return "Wait for the current meeting to finish saving or transcribing before retrying."
        }
        if meetingSession.isSpeakerReviewPending {
            return "Finish naming speakers on the island (Who spoke?) before retrying a failed meeting."
        }
        return nil
    }

    var savedMeetingRetranscriptionUnavailableReason: String? {
        SavedMeetingRetranscriptionAvailabilityPolicy.unavailableReason(
            isDictationActive: sttRouter.isRecording || sttRouter.isTranscribing,
            isMeetingRecording: meetingSession.isRecording,
            isPreparingModels: meetingSession.state == .loadingModels,
            hasMeetingWork: meetingSession.hasRuntimeDiagnosticsWork
        )
    }
}

/// Caches the derived Meetings-page speaker option list and lowercased-name
/// lookup keyed by `(model, profilesVersion)` so `SpeakerPeopleSettingsViewModel`
/// stays standalone while `TranscriptedSettingsView` never re-maps 400+ people
/// on every body pass.
@MainActor
private final class HomeKnownPeopleDirectoryCache {
    struct Entry {
        weak var model: SpeakerPeopleSettingsViewModel?
        let version: UInt64
        let options: [SpeakerNameChoice]
        let byLowercasedName: [String: SpeakerNameChoice]
    }

    static let shared = HomeKnownPeopleDirectoryCache()
    private var cached: Entry?

    func entry(for model: SpeakerPeopleSettingsViewModel) -> Entry {
        let version = model.profilesVersion
        if let cached, cached.model === model, cached.version == version {
            return cached
        }
        let options = SpeakerNameSuggestionSource.options(from: model.profiles, excluding: nil)
        let built = Entry(
            model: model,
            version: version,
            options: options,
            byLowercasedName: HomeMeetingPerson.indexByLowercasedName(options)
        )
        cached = built
        return built
    }
}
