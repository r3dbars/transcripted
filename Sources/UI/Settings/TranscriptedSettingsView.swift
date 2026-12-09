import AppKit
import Observation
import SwiftUI
import TranscriptedCore
import UniformTypeIdentifiers

struct TranscriptedSettingsView: View {
    @Bindable var navigation: TranscriptedSettingsNavigationModel
    @ObservedObject var speakerPeopleModel: SpeakerPeopleSettingsViewModel
    @ObservedObject var sttRouter: STTRouter
    /// Not observed (it publishes every tick): `meetingRender` redraws only
    /// on what the shell shows, `recordingClock` feeds Home's elapsed label.
    let meetingSession: MeetingSessionController
    @StateObject private var meetingRender: SettingsShellMeetingRenderGate
    @State private var recordingClock: SettingsRecordingClock
    @ObservedObject var sparkleUpdater: SparkleUpdaterController

    let actions: TranscriptedSettingsActions
    let writingController: WritingController

    @State var dictationTriggerSystemWarning = PhysicalDictationTriggerPreferences.functionKeyConflictWarning(
        for: PhysicalDictationTriggerPreferences.pushToTalkBinding()
    )
    @State var dictationShortcutsEnabled = HotkeyPreferences.dictationShortcutsEnabled()
    @State var dictationKeyBehavior = HotkeyPreferences.dictationKeyBehavior()
    @StateObject var shortcutRecorder = ShortcutRecorderModel()
    @State var showTranscriptedInDock = DockVisibilityPreferences.isVisible()
    /// Seeded from the saved choice; `refreshState()` reads the real status
    /// off main. `SMAppService.status` is a blocking XPC call, and this
    /// initializer runs on main every time the view is rebuilt.
    @State var launchAtLogin = LaunchAtLoginController.savedChoiceState
    @State var launchAtLoginReadGeneration = 0
    @State var launchAtLoginFailureMessage: String?
    @State var showCorrectionsSheet = false
    /// Section id the combined settings page should scroll to on next render
    /// (set by Home attention deep-links); cleared after the scroll fires.
    @State var settingsScrollTargetID: String?
    @State var customDictionaryText = CustomDictionaryPreferences.rawText()
    @State var customDictionaryRows = CorrectionDraftRow.rows(from: CustomDictionaryPreferences.rawText())
    @State var customDictionaryPreviewInput = ""
    @State var customDictionaryNote: String?
    @State var showCorrectionPreview = false
    @State var dictationCleanupEnabled = DictationCleanupPreferences.isEnabled()
    @State var dictationSmartCleanupEnabled = DictationCleanupPreferences.isSmartCleanupEnabled()
    @State var dictationMuffleEnabled = DictationMufflePreferences.isEnabled()
    @State var showAdvancedCorrectionsText = false
    @StateObject var pastMeetingsModel = DictionaryPastMeetingsModel()
    @State var pastMeetingsFixConfirmation: DictionaryPastMeetingsRow?
    @State var preferredTranscriptionModel = TranscriptionModelPreferences.preferredModel()
    @State var showClearCorrectionsConfirm = false
    @State var uiSoundsEnabled = UISoundPreferences.isEnabled()
    @State var autoEnterEnabled = DictationAutoSendPreferences.isEnabled()
    @State var keepRecommendedMicrophoneActive = DictationPersistentInputPreferences.isEnabled()
    @State var preferredDictationInputUID = DictationPersistentInputPreferences.preferredDeviceUID()
    // The Mac mic recorder switch is set outside the app, so this is read
    // with the other settings rather than observed.
    @State var pinnedMicrophoneRecorderOn = PinnedMicrophoneCapturePreferences.isEnabled()
    @State var microphoneChoice = MicrophoneChoicePreferences.choice()
    @State var availableDictationInputs = (try? CoreAudioInputDeviceLookup.availableInputDevices()) ?? []
    @State var autoEnterKey = DictationAutoSendPreferences.sendKey()
    @State var autoEnterAllowedBundleIDs = DictationAutoSendPreferences.allowedBundleIDs()
    @State var autoEnterAppCandidates: [AutoEnterAppCandidate] = []
    @State var autoEnterInstalledAppNames: [String: String] = [:]
    @State var autoEnterCandidatesRefreshTask: Task<Void, Never>?
    @State var autoEnterCandidatesRefreshGeneration = SupersessionEpoch()
    @State var crashReportingEnabled = CrashReportingPreferences.isEnabled()
    @State var anonymousAnalyticsEnabled = AnalyticsPreferences.isEnabled()
    @State var diagnosticsActionStatus: SupportDiagnosticsStatus?
    @State var diagnosticEventSendInFlight = false
    @State var permissionStates = PermissionSnapshot.current()
    @State var permissionRevalidationTask: Task<Void, Never>?
    @State var captureLibraryURL = FileManager.default.transcriptedCaptureLibraryDir
    @State var unavailableCaptureLibraryPath = TranscriptedStoragePreferences.unavailableCustomCaptureLibraryPath()
    @State var pendingCaptureLibraryChoice: PendingCaptureLibraryChoice?
    @State var captureLibraryMigrationInProgress = false
    @State var captureLibraryMigrationStatus: String?
    @State var homeDashboardRefreshTask: Task<Void, Never>?
    @State var homeDashboardRefreshInFlight = false
    @State var homeDashboardRefreshGeneration = SupersessionEpoch()
    @State var lastHomeDashboardRefreshStartedAt: Date?
    @State var modelCacheSnapshot: ModelCacheSnapshot?
    @State var modelCacheLoading = false
    @State var modelCacheSnapshotOrder = RefreshPublicationOrder()
    @State var modelCacheCleanupInProgress = false
    @State var modelCacheCleanupStatus: String?
    @State var meetingMicProcessingMode = MicrophoneProcessingPreferences.mode()
    @State var showsMicBoostMigrationNote = MicrophoneProcessingPreferences.showsBoostMigrationNote()
    @State var showsDictationKeyMovedNotice = DictationShortcutUpgrade.showsMovedToRightOptionNotice()
    @State var micBoostHintsHiddenThrough = MicrophoneProcessingPreferences.micBoostHintsHiddenThrough()
    @State var useSystemMeetingMicrophone = MeetingMicrophonePreferences.usesSystemInput()
    @State var splitLocalSpeakersEnabled = LocalSpeakerPreferences.isEnabled()
    @State var autoDetectCallsEnabled = AutoCallDetectionPreferences.isEnabled()
    @State var autoRecordDetectedCallsEnabled = AutoRecordDetectedCallsPreferences.isStoredOn()
    @State var confirmsAutoRecordConsent = false
    @State var audioRetentionWindow = AudioStoragePreferences.deleteAudioAfter()
    @State var dictationAudioKeepWindow = AudioStoragePreferences.dictationAudioKeepWindow()
    /// The window controller owns it, so a close turns its refresh off at once.
    @ObservedObject var homeViewModel: HomeViewModel
    @ObservedObject var todayViewModel: TodayViewModel
    /// Meetings' and Dictations' header counts.
    @ObservedObject var libraryTotals: LibraryTotalsModel
    @State var homeCopiedRowID: String?
    @State var homeDeleteConfirmation: HomeDeleteConfirmation?
    @State var homeDeleteFailure: HomeDeleteFailure?
    @StateObject var feedbackComposer = FeedbackComposerModel(logsProvider: {
        UsageHealthStore.shared.snapshot().failures.prefix(3).map {
            FeedbackLogEntry(kind: $0.kind, stage: $0.stage, version: $0.version)
        }
    }, failureLogKept: { AnalyticsPreferences.isEnabled() })
    @State var feedbackIsPresented = false
    @State var homeFindIsVisible = false
    /// The footer's own update check; see `SettingsFooterVersionCheck`.
    @State var footerVersionCheck = SettingsFooterVersionCheck()
    @State var homeFindConsumedFocusToken = 0
    @State var homeRevealConsumedToken = 0
    /// A meeting the pill's Open asked Home to expand, waiting for it to
    /// appear in the loaded list.
    @State var homePendingRevealMeetingKey: String?
    @State var homeFindFieldFocusToken = 0
    @State var homeExpandedMeetingID: String?
    @State var homeExpandedMeetingPreview: HomeMeetingPreview?
    /// The open card's transcript changed while the window was closed.
    @State var homeOpenCardNeedsReread = false
    /// The open Meetings card's transcript reveal; Rename carries it over.
    @State var homeMeetingOpenState = MeetingsPageOpenState()
    @State var meetingPageIsOpen = false
    @ObservedObject var captureUndo = CaptureUndoManager.shared
    @State var homeDeletionIDs: Set<String> = []  // meeting ids and dictation undo ids being deleted
    @State var homeMeetingSearchQuery = ""
    /// Home's Starred filter: only starred meetings, across the whole library.
    @State var homeStarredOnly = false
    @State var homeMeetingPreviewLoadTask: Task<Void, Never>?
    @State var homeMeetingPreviewCache = HomeMeetingPreviewCache()
    @State var modelCacheCleanupStatusDetails: String?
    @State var captureLibraryMigrationStatusDetails: String?
    @State var speakerInboxScrollRequest = 0
    @State var speakerInboxScrollAwaitingQueue = false
    /// Today's setup checklist: dismissed or done means gone for good.
    @AppStorage(TodaySetupChecklistPreferences.dismissedKey) var todaySetupRetired = false
    @AppStorage(TodaySetupChecklistPreferences.triedFileImportKey) var todaySetupTriedFileImport = false
    /// Setup finished on a build with the checklist; older setups never get it.
    @AppStorage(PermissionsOnboardingPreferences.finishedWithTodayChecklistKey) var todaySetupOffered = false
    /// Nil until the off-main check of the agents' configs answers.
    @State var todayAgentConnected: Bool?
    @State var dictationRevealConsumedToken = 0
    /// A dictation a Today click asked Dictations to scroll to.
    @State var dictationPendingReveal: DictationPendingReveal?

    init(
        appState: TranscriptedAppState,
        navigation: TranscriptedSettingsNavigationModel,
        speakerPeopleModel: SpeakerPeopleSettingsViewModel,
        todayViewModel: TodayViewModel,
        libraryTotals: LibraryTotalsModel,
        homeViewModel: HomeViewModel,
        actions: TranscriptedSettingsActions
    ) {
        self.navigation = navigation
        self.speakerPeopleModel = speakerPeopleModel
        self.todayViewModel = todayViewModel
        self.libraryTotals = libraryTotals
        self.homeViewModel = homeViewModel
        self.actions = actions
        self.writingController = appState.writingController
        _sttRouter = ObservedObject(wrappedValue: appState.sttRouter)
        let meetingSession = appState.meetingSession
        self.meetingSession = meetingSession
        _meetingRender = StateObject(wrappedValue: SettingsShellMeetingRenderGate(
            session: meetingSession,
            navigation: navigation
        ))
        _recordingClock = State(initialValue: SettingsRecordingClock(durations: meetingSession.$recordingDuration))
        _sparkleUpdater = ObservedObject(wrappedValue: appState.sparkleUpdater)
    }

    var body: some View {
        // Things-style two-tone split: solid darker sidebar, solid lighter
        // content, no toolbar chrome. The sidebar is permanent and narrow —
        // six places, Settings, Feedback and the version need no more.
        HStack(spacing: 0) {
            sidebarColumn
                .frame(width: 184)

            detailColumn
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 880, minHeight: 640)
        .background(LibraryTokens.contentBackground.ignoresSafeArea())
        // Ink, not the Mac's accent: switches, checkboxes, progress, focus.
        .transcriptedRootTint()
        .environment(recordingClock)
        // One Home alert modifier: stacking legacy `.alert(item:)` shadows
        // earlier presenters, so `rootAlertBinding` routes both states.
        .alert(item: rootAlertBinding) { alert in
            switch alert {
            case .deleteConfirmation(let confirmation):
                // Cancel is the primary (default) button so Return lands on the
                // safe, reversible choice; the destructive action stays a clearly
                // marked `.destructive` secondary button.
                return Alert(
                    title: Text(confirmation.title),
                    message: Text(confirmation.message),
                    primaryButton: .cancel(),
                    secondaryButton: .destructive(Text(confirmation.confirmTitle)) {
                        confirmation.perform()
                    }
                )
            case .deleteFailure(let failure):
                return failure.alert(copyDetails: copyHomeFailureDetails)
            }
        }
        .task(id: navigation.presentationID) {
            finishPagesLeftWhileClosed()
            // A reopen that beat the pending detach never fires the page's
            // onAppear, so catch a change the open card missed here too.
            rereadOpenMeetingCardIfChangedWhileClosed()
            if let alert = meetingSession.artifactRecoveryAlert {
                handleMeetingArtifactRecoveryAlert(alert)
            }
            refreshState()
            trackSettingsFeatureDiscovery(for: navigation.presentedPage, source: navigation.presentationSource)
        }
        .onChange(of: navigation.isWindowOpen) { _, _ in updateLibraryVisibility() }
        .onChange(of: navigation.selectedPage) { oldPage, page in
            if oldPage == .people && page != .people {
                SpeakerClipPlayback.stop()
            }
            refreshRecentCaptures()
            if page == .people {
                speakerPeopleModel.refresh()
            }
            if pageShowsAutoEnterSettings(page) {
                refreshAutoEnterPreferences(includeCandidates: true)
            }
            let isPresentationSelectionChange = page == navigation.presentedPage
            if !isPresentationSelectionChange {
                trackSettingsFeatureDiscovery(for: page, source: "navigation")
            }
        }
        .onChange(of: meetingSession.lastSavedTranscriptURL) { _, newURL in
            refreshRecentCaptures(isLibraryChange: true)
            if SettingsSpeakerQueueRefreshPolicy.shouldRefreshAfterMeetingTranscriptSave(newURL) {
                speakerPeopleModel.refresh()
            }
        }
        .onChange(of: meetingSession.savedMeetingReplacementCommitCount) { _, _ in
            refreshRecentCaptures(isLibraryChange: true)
            speakerPeopleModel.refresh()
        }
        .onReceive(meetingSession.$artifactRecoveryAlert) { alert in
            guard let alert else { return }
            handleMeetingArtifactRecoveryAlert(alert)
        }
        .onReceive(NotificationCenter.default.publisher(for: .dictationTranscriptDidSave).receive(on: DispatchQueue.main)) { _ in
            refreshRecentCaptures(isLibraryChange: true, recountTotals: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: .transcriptionModelPreferenceDidChange)) { _ in
            preferredTranscriptionModel = TranscriptionModelPreferences.preferredModel()
        }
        .onReceive(NotificationCenter.default.publisher(for: .dockVisibilityPreferencesDidChange)) { _ in
            refreshDockVisibility()
        }
        .onReceive(NotificationCenter.default.publisher(for: .hotkeysDidChange)) { _ in
            refreshShortcutState()
        }
        .onReceive(NotificationCenter.default.publisher(for: .localSpeakerPrefsDidChange)) { _ in
            splitLocalSpeakersEnabled = LocalSpeakerPreferences.isEnabled()
        }
        .onReceive(NotificationCenter.default.publisher(for: .autoCallDetectionPrefsDidChange)) { _ in
            autoDetectCallsEnabled = AutoCallDetectionPreferences.isEnabled()
            autoRecordDetectedCallsEnabled = AutoRecordDetectedCallsPreferences.isStoredOn()
        }
        .onReceive(NotificationCenter.default.publisher(for: .autoRecordDetectedCallsPrefsDidChange)) { _ in
            autoRecordDetectedCallsEnabled = AutoRecordDetectedCallsPreferences.isStoredOn()
        }
        .onReceive(NotificationCenter.default.publisher(for: .microphoneProcessingPrefsDidChange)) { _ in
            // The Home row's "Boost mic next meeting" action and the launch
            // migration change these outside Settings; keep an open window in sync.
            meetingMicProcessingMode = MicrophoneProcessingPreferences.mode()
            showsMicBoostMigrationNote = MicrophoneProcessingPreferences.showsBoostMigrationNote()
            micBoostHintsHiddenThrough = MicrophoneProcessingPreferences.micBoostHintsHiddenThrough()
        }
        .onReceive(UserDefaults.standard.publisher(for: \.customDictionaryRawText).receive(on: DispatchQueue.main)) { _ in
            reloadCustomDictionaryIfChangedElsewhere()
        }
        .onReceive(NotificationCenter.default.publisher(for: .meetingMicrophonePreferenceChanged)) { _ in
            useSystemMeetingMicrophone = MeetingMicrophonePreferences.usesSystemInput()
        }
        .onReceive(NotificationCenter.default.publisher(for: .transcriptedPermissionsDidChange)) { _ in
            // Reopening refreshes permissions; a closed window reads nothing.
            guard navigation.isWindowOpen else { return }
            refreshPermissions()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshAfterAppActivation()
        }
        // NSWorkspace posts wake on its own center, not the default one.
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)) { _ in
            refreshAfterAppActivation()
        }
        .task(id: captureLibraryURL) { await watchLibraryFolderForOutsideChanges() }
        .onDisappear {
            // Closing the window takes this root out of it; that keeps
            // Home's state for the reopen (`SettingsWindowContentHost`).
            guard navigation.isWindowOpen else { return }
            homeDashboardRefreshTask?.cancel()
            homeDashboardRefreshTask = nil
            homeDashboardRefreshInFlight = false
            homeMeetingPreviewLoadTask?.cancel()
            homeMeetingPreviewLoadTask = nil
            homeViewModel.cancel()
        }
    }

    func scrollToSpeakerInbox(using proxy: ScrollViewProxy) {
        Task { @MainActor in
            await Task.yield()
            withAnimation(Self.homeRowAnimation) {
                proxy.scrollTo(SpeakerPeopleSettingsSection.ScrollTarget.reviewQueue, anchor: .top)
            }
        }
    }

    func handleCopyDictation(_ entry: SavedDictationEntry) {
        trackSettingsAction("copy_dictation", page: .home)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let copied = ProductUsageTelemetry.copy(kind: .dictation, surface: .dictations, artifactDate: entry.createdAt) {
            pasteboard.setString(entry.text, forType: .string)
        }
        if copied { flashCopied(rowID: entry.id) }
    }

    func handleCopyMeeting(_ item: RecentMeetingItem) {
        trackSettingsAction("copy_meeting", page: .home)
        // Read and assemble off main; write the clipboard on main.
        Task { @MainActor in
            let result = await Self.loadCopyMeetingText(for: item)
            switch result {
            case .missingFile:
                HomeMeetingActionTelemetry.emit(
                    HomeMeetingActionTelemetry.copyEvents(for: .missingFile),
                    artifactDate: item.date
                )
                presentHomeActionFailure(
                    title: "Couldn't copy meeting",
                    message: SettingsArtifactMessage.meetingTranscriptNotFound,
                    retry: {
                        handleCopyMeeting(item)
                    }
                )
            case .readFailure:
                HomeMeetingActionTelemetry.emit(
                    HomeMeetingActionTelemetry.copyEvents(for: .readFailure),
                    artifactDate: item.date
                )
                presentHomeActionFailure(
                    title: "Couldn't copy meeting",
                    message: "Transcripted found this meeting's transcript but couldn't read it. The file may be open exclusively elsewhere or corrupted.",
                    retry: {
                        handleCopyMeeting(item)
                    }
                )
            case .success(let text, let usedBundle):
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                let copied = ProductUsageTelemetry.copy(kind: .meeting, surface: .meetings, artifactDate: item.date) {
                    pasteboard.setString(text, forType: .string)
                }
                HomeMeetingActionTelemetry.emit(
                    HomeMeetingActionTelemetry.copyEvents(for: .resolved(usedBundle: usedBundle, copied: copied)),
                    artifactDate: item.date
                )
                if copied { flashCopied(rowID: item.id) }
            }
        }
    }

    /// `languageSelection` nil keeps the language the transcript was saved
    /// with; Transcribe again in… passes the one picked.
    private func handleRetranscribeMeeting(_ item: RecentMeetingItem, languageSelection: TranscriptionLanguageSelection? = nil) {
        guard let input = item.audio?.retranscriptionInput else {
            presentHomeActionFailure(
                title: "Couldn't transcribe meeting again",
                message: "Transcripted couldn't find this meeting's audio. It may have been moved, or deleted by the Delete meeting audio after setting.",
                retry: {
                    handleRetranscribeMeeting(item, languageSelection: languageSelection)
                }
            )
            return
        }

        // Re-resolve paths that may have moved since scanning.
        let micURL = input.micURL.flatMap { OwnFileResolver.resolveExistingFile(candidateURLs: [$0]) }
        guard let systemURL = OwnFileResolver.resolveExistingFile(candidateURLs: [input.systemURL]) else {
            presentHomeActionFailure(
                title: "Couldn't transcribe meeting again",
                message: SettingsArtifactMessage.meetingRetainedAudioNotFound,
                retry: {
                    handleRetranscribeMeeting(item, languageSelection: languageSelection)
                }
            )
            return
        }

        trackSettingsAction("retranscribe_saved_meeting", page: .home)
        Task { @MainActor in
            let didStart = await meetingSession.retranscribeSavedMeeting(
                micAudioURL: micURL,
                systemAudioURL: systemURL,
                title: item.title,
                transcriptURL: item.transcriptURL,
                recordingDate: item.startDate ?? item.date,
                expectedTranscriptID: item.captureID,
                languageSelection: languageSelection
            )
            if !didStart {
                presentHomeActionFailure(
                    title: "Couldn't transcribe meeting again",
                    message: "Transcripted couldn't transcribe this meeting's audio again. The saved files may be incomplete or already in use.",
                    retry: {
                        handleRetranscribeMeeting(item, languageSelection: languageSelection)
                    }
                )
            }
        }
    }

    /// Expand a capture in place (quiet-library interaction). Clicking the
    /// same row again, pressing Esc, or expanding another row collapses it.
    func toggleHomeMeetingExpansion(_ item: RecentMeetingItem) {
        // The row still listed under its old path while a rename settles is
        // the open one.
        let current = homeMeetingOpenState.isOpen(item.id, expandedID: homeExpandedMeetingID) ? item.id : homeExpandedMeetingID
        guard MeetingsPageOpenState.nextOpenID(current: current, tapped: item.id) != nil else {
            // Closing only folds the card; audio started from its play
            // button keeps playing. Leaving the page or Esc still stops it.
            collapseHomeMeetingExpansion(stopsPlayback: false)
            return
        }
        trackSettingsAction("preview_recent_meeting", page: .home)
        // The opened card reads this one transcript off the main thread, so
        // its line count and reveal are ready; closed rows never read one.
        withAnimation(Self.homeRowAnimation) {
            homeMeetingOpenState.sync(openID: item.id)
            homeExpandedMeetingID = item.id
        }
        // A reopened card shows its last read at once; the load below
        // re-reads only if the file changed since (nil = still current).
        homeExpandedMeetingPreview = homeMeetingPreviewCache.cachedPreview(for: item)
        homeMeetingPreviewLoadTask?.cancel()
        homeMeetingPreviewLoadTask = Task { @MainActor in
            let readResult = await homeMeetingPreviewCache.load(item)
            guard !Task.isCancelled, homeExpandedMeetingID == item.id, let readResult else { return }
            switch readResult {
            case .success(let markdown, let content, let timed):
                homeExpandedMeetingPreview = HomeMeetingPreview(
                    item: item,
                    markdown: markdown,
                    content: content,
                    timed: timed
                )
                HomeMeetingActionTelemetry.emit(
                    HomeMeetingActionTelemetry.previewEvents(loaded: true),
                    artifactDate: item.date
                )
            case .failure(let message):
                homeExpandedMeetingPreview = HomeMeetingPreview(item: item, markdown: "", readError: message)
                HomeMeetingActionTelemetry.emit(
                    HomeMeetingActionTelemetry.previewEvents(loaded: false),
                    artifactDate: item.date
                )
            }
        }
    }

    /// A reopen on another page than the window closed on: run the leaving
    /// work the closed page's `onDisappear` kept back for a same-page reopen.
    func finishPagesLeftWhileClosed() {
        for page in navigation.takePagesLeftWhileClosed() {
            switch page {
            case .home:
                endPendingHomeMeetingReveal()
                collapseHomeMeetingExpansion()
            case .today:
                todayViewModel.cancel()
            default:
                break
            }
        }
    }

    /// An island Open still waiting for its meeting to load. It's for this
    /// visit only: kept past a close, it would pop the meeting open and clear
    /// the search on a reopen hours later.
    func endPendingHomeMeetingReveal() {
        homeViewModel.finishMeetingReveal(token: homeRevealConsumedToken)
        homePendingRevealMeetingKey = nil
    }

    func collapseHomeMeetingExpansion(stopsPlayback: Bool = true) {
        homeMeetingPreviewLoadTask?.cancel()
        if stopsPlayback {
            MeetingAudioPlayback.shared.stop()
        }
        withAnimation(Self.homeRowAnimation) {
            homeMeetingOpenState.sync(openID: nil)
            homeExpandedMeetingID = nil
        }
        homeExpandedMeetingPreview = nil
        homeOpenCardNeedsReread = false
    }

    /// Opening and closing a Meetings row: gentle, and none with Reduce Motion.
    static var homeRowAnimation: Animation? {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .snappy(duration: 0.22)
    }

    static func readMeetingMarkdown(at url: URL) async -> HomeMeetingMarkdownReadResult {
        await Task.detached(priority: .userInitiated) {
            // Follow transcripts renamed since scanning.
            let resolved = OwnFileResolver.resolveExistingFile(candidateURLs: [url]) ?? url
            do {
                let markdown = try String(contentsOf: resolved, encoding: .utf8)
                let content = HomeMeetingPreviewContent.make(from: markdown)
                let timed = HomeMeetingTimedLines(content.transcriptLines)
                return .success(markdown, content, timed)
            } catch {
                return .failure(error.localizedDescription)
            }
        }.value
    }

    private static func loadCopyMeetingText(for item: RecentMeetingItem) async -> HomeCopyMeetingReadResult {
        await Task.detached(priority: .userInitiated) {
            HomeCopyMeetingReader.read(title: item.displayTitle, date: item.date, transcriptURL: item.transcriptURL)
        }.value
    }

    private func submitHomeFeedback() {
        feedbackComposer.open(area: "meetings")
        feedbackIsPresented = true
    }

    private func flashCopied(rowID: String) {
        homeCopiedRowID = rowID
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            if homeCopiedRowID == rowID {
                homeCopiedRowID = nil
            }
        }
    }

    func dictationRowMenuItems(for entry: SavedDictationEntry) -> [HomeRowMenuItem] {
        HomeRowMenuPolicy.dictationEntries.compactMap { menuEntry in
            let title = menuEntry.fixedTitle ?? ""
            switch menuEntry {
            case .openMarkdown:
                return HomeRowMenuItem(title: title, symbolName: menuEntry.symbolName) {
                    trackSettingsAction("open_recent_dictation_file", page: .home)
                    let didOpen = openOwnFile(
                        candidateURLs: [entry.url],
                        failureTitle: "Couldn't open dictation",
                        failureMessage: SettingsArtifactMessage.dictationFileNotFound,
                        onComplete: { ProductUsageTelemetry.trackResult(kind: .dictation, action: .openMarkdown, surface: .rowMenu, succeeded: $0, artifactDate: entry.createdAt) }
                    )
                    ActivationTelemetry.trackArtifactAction(
                        artifactKind: .dictation,
                        actionKind: .openMarkdown,
                        surface: .homeMenu,
                        artifactDate: entry.createdAt,
                        result: didOpen ? .success : .failed
                    )
                    ActivationTelemetry.trackHabitLoopAction(
                        actionKind: .reviewYesterday,
                        surface: .homeMenu,
                        artifactKind: .dictation,
                        artifactDate: entry.createdAt,
                        result: didOpen ? .success : .failed
                    )
                }
            case .revealDictation:
                return HomeRowMenuItem(title: title, symbolName: menuEntry.symbolName, automationIdentifier: DictationRowMenuIdentifier.reveal) {
                    trackSettingsAction("reveal_dictation_in_finder", page: .home)
                    let didReveal = revealOwnFile(
                        candidateURLs: [entry.url],
                        failureTitle: "Couldn't show dictation",
                        failureMessage: SettingsArtifactMessage.dictationFileNotFound
                    )
                    ActivationTelemetry.trackArtifactAction(
                        artifactKind: .dictation,
                        actionKind: .revealFolder,
                        surface: .homeMenu,
                        artifactDate: entry.createdAt,
                        result: didReveal ? .success : .failed
                    )
                }
            case .renameMeeting, .starMeeting, .unstarMeeting, .reportIssue, .showTranscript, .reviewSpeakers, .boostMic, .retranscribe, .retranscribeInLanguage, .showAudio, .deleteMeeting:
                return nil
            }
        }
    }

    func meetingRowMenuItems(for item: RecentMeetingItem) -> [HomeRowMenuItem] {
        let audioRevealURLs = HomeMeetingRowActionTargets.audioRevealURLs(for: item)
        // The opened card always lists Who spoke? (greyed until it has a
        // card to open); closed rows keep it for voices still to name.
        let whoSpoke = homeWhoSpokeAvailability(for: item)
        let entries = HomeRowMenuPolicy.meetingEntries(
            hasPendingSpeakerReview: hasSpeakerReviewWork(for: item) || whoSpoke != .hidden,
            offersMicBoost: RecentMeetingMicBoostHintPolicy.shouldOfferEnableAction(
                audioHealth: item.audioHealth,
                meetingDate: item.date,
                voiceProcessingPreferenceEnabled: meetingMicProcessingMode.usesAppleVoiceProcessing,
                hintsHiddenThrough: micBoostHintsHiddenThrough
            ),
            hasAudioRevealTarget: !audioRevealURLs.isEmpty,
            hasRetranscriptionInput: item.audio?.retranscriptionInput != nil,
            isStarred: item.isStarred
        )
        return entries.compactMap { menuEntry in
            let title = menuEntry.fixedTitle ?? ""
            let symbolName = menuEntry.symbolName
            switch menuEntry {
            case .renameMeeting:
                return HomeRowMenuItem(title: title, symbolName: symbolName, automationIdentifier: HomeMeetingRenameAffordance.automationIdentifier) {
                    promptRenameMeeting(item)
                }
            case .starMeeting, .unstarMeeting:
                // Keep audio: the same `starred` flag retention reads.
                return HomeRowMenuItem(
                    title: title,
                    symbolName: symbolName,
                    automationIdentifier: "transcripted.home.meeting.star-toggle",
                    isChecked: menuEntry.isChecked,
                    toolTip: menuEntry.toolTip
                ) {
                    toggleMeetingStar(item)
                }
            case .reportIssue:
                return HomeRowMenuItem(title: title, symbolName: symbolName) {
                    trackSettingsAction("flag_meeting", page: .home)
                    submitHomeFeedback()
                }
            case .showTranscript:
                return HomeRowMenuItem(title: title, symbolName: symbolName) {
                    trackSettingsAction("reveal_meeting_in_finder", page: .home)
                    let didReveal = revealOwnFile(
                        candidateURLs: HomeMeetingRowActionTargets.transcriptRevealURLs(for: item),
                        failureTitle: "Couldn't show transcript",
                        failureMessage: SettingsArtifactMessage.meetingTranscriptNotFound
                    )
                    ActivationTelemetry.trackArtifactAction(
                        artifactKind: .meeting,
                        actionKind: .revealFolder,
                        surface: .homeMenu,
                        artifactDate: item.date,
                        result: didReveal ? .success : .failed
                    )
                    ActivationTelemetry.trackHabitLoopAction(
                        actionKind: .openRecentMeeting,
                        surface: .homeMenu,
                        artifactKind: .meeting,
                        artifactDate: item.date,
                        result: didReveal ? .success : .failed
                    )
                }
            case .reviewSpeakers:
                let title = HomeRowMenuPolicy.whoSpokeTitle(voicesToName: speakerPeopleModel.voicesToName(forTranscript: item.transcriptURL))
                return HomeRowMenuItem(
                    title: title,
                    symbolName: symbolName,
                    isEnabled: whoSpoke == .enabled,
                    toolTip: whoSpoke == .enabled ? nil : "No speakers to name yet"
                ) {
                    // Queued voices get the queue's card; otherwise the card
                    // is built from the opened transcript.
                    openWhoSpokeCard(for: item)
                }
            case .boostMic:
                return HomeRowMenuItem(title: title, symbolName: symbolName, placement: menuEntry.placement) {
                    // One meeting only, like the in-meeting Boost Mic prompt.
                    trackSettingsToggle("meeting_mic_boost_next_meeting", enabled: true, page: .home)
                    MicrophoneProcessingPreferences.requestBoostForNextMeeting()
                    micBoostHintsHiddenThrough = MicrophoneProcessingPreferences.micBoostHintsHiddenThrough()
                }
            case .retranscribe:
                return HomeRowMenuItem(
                    title: RecentMeetingRetranscriptionMenuActionPolicy.title(
                        globalUnavailableReason: savedMeetingRetranscriptionUnavailableReason
                    ),
                    symbolName: symbolName,
                    isEnabled: RecentMeetingRetranscriptionMenuActionPolicy.isEnabled(
                        globalUnavailableReason: savedMeetingRetranscriptionUnavailableReason
                    )
                ) {
                    handleRetranscribeMeeting(item)
                }
            case .retranscribeInLanguage:
                return retranscribeInLanguageMenuItem(
                    title: title, symbolName: symbolName,
                    languageModel: sttRouter.selectedMeetingModel
                ) {
                    handleRetranscribeMeeting(item, languageSelection: $0)
                }
            case .showAudio:
                return HomeRowMenuItem(title: title, symbolName: symbolName, placement: menuEntry.placement) {
                    trackSettingsAction("reveal_meeting_audio_in_finder", page: .home)
                    revealOwnFile(
                        candidateURLs: audioRevealURLs,
                        failureTitle: "Couldn't show audio",
                        failureMessage: SettingsArtifactMessage.meetingRetainedAudioNotFound
                    )
                }
            case .deleteMeeting:
                return HomeRowMenuItem(title: title, symbolName: symbolName, isDestructive: menuEntry.isDestructive) {
                    trackSettingsAction("delete_meeting_request", page: .home)
                    deleteMeetingWithUndo(item)
                }
            case .openMarkdown, .revealDictation:
                return nil
            }
        }
    }

    /// Quiet-library delete: trash immediately, offer an inline Undo for a few
    /// seconds instead of a confirmation dialog. Files move to the Trash (not
    /// a permanent delete), so even a missed Undo window is recoverable.
    ///
    /// Planning and Trash share the transcript writer's serializer, off the
    /// main actor, so an in-flight rewrite cannot resurrect a deleted meeting.
    private func deleteMeetingWithUndo(_ item: RecentMeetingItem) {
        guard !captureUndo.isPending(item.id),
              homeDeletionIDs.insert(item.id).inserted else { return }
        if homeMeetingOpenState.isOpen(item.id, expandedID: homeExpandedMeetingID) {
            collapseHomeMeetingExpansion()
        }
        if let audio = item.audio {
            MeetingAudioPlayback.shared.stopIfActive(attachmentIDs: [audio.id])
        }
        Task { @MainActor in
            defer { homeDeletionIDs.remove(item.id) }
            do {
                let payload = try await Task.detached(priority: .userInitiated) {
                    try HomeMeetingDeletion.trash(item)
                }.value
                noteLibraryChangeByApp()  // it's in the Trash: recount
                MeetingAudioPlayback.shared.stopIfActive(attachmentIDs: Set(payload.plan.audioAttachmentIDs))
                captureUndo.stage(
                    id: item.id,
                    message: CaptureUndoMessage.deleted(item.displayTitle),
                    undoAction: {
                        Task { @MainActor in
                            await Task.detached(priority: .userInitiated) {
                                HomeMeetingDeletion.restore(payload)
                            }.value
                            refreshRecentCaptures(isLibraryChange: true)
                        }
                    },
                    finalize: { refreshRecentCaptures(isLibraryChange: true, recountTotals: false) },
                    // A deleted meeting must not live on as a dictionary-fix
                    // backup, even when the app quits inside the Undo window.
                    makePermanent: { [deletedTranscripts = payload.plan.transcriptURLs] in
                        DictionaryPastMeetingBackupStore.default().removeBackups(forMeetingsAt: deletedTranscripts)
                    }
                )
                trackSettingsAction("delete_meeting_confirm", page: .home)
            } catch HomeMeetingDeletionError.retranscriptionInProgress {
                // Refreshing the list can't help here; trying the delete again
                // once transcription finishes can.
                presentHomeActionFailure(
                    title: HomeActionFailureCopy.deleteMeetingTitle,
                    message: HomeMeetingDeletionError.retranscriptionInProgress.localizedDescription,
                    retry: { deleteMeetingWithUndo(item) }
                )
            } catch let error as HomeMeetingDeletionError {
                refreshRecentCaptures(isLibraryChange: true)
                presentHomeActionFailure(
                    title: HomeActionFailureCopy.deleteMeetingTitle,
                    message: error.localizedDescription,
                    retryTitle: "Refresh meetings",
                    retry: { refreshRecentCaptures(isLibraryChange: true) }
                )
            } catch {
                presentHomeDeleteFailure(
                    title: HomeActionFailureCopy.deleteMeetingTitle,
                    error: error,
                    retry: { deleteMeetingWithUndo(item) }
                )
            }
        }
    }
}

// User-facing copy for the "we can't find this artifact on disk" failures that
// several Settings actions surface. Centralized so the identical strings are
// not re-typed at each call site and can't drift apart.
enum SettingsArtifactMessage {
    static let meetingTranscriptNotFound =
        "Transcripted couldn't find this meeting's transcript on disk. It may have been moved, renamed, or deleted outside the app."
    static let dictationFileNotFound =
        "Transcripted couldn't find this dictation's file on disk. It may have been moved, renamed, or deleted outside the app."
    static let meetingRetainedAudioNotFound =
        "Transcripted couldn't find this meeting's audio on disk. It may have been moved, or deleted by the Delete meeting audio after setting."
}
