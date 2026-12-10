import AppKit
import Observation
import SwiftUI
import TranscriptedCore
import UniformTypeIdentifiers

extension TranscriptedSettingsView {
    var settingsFooterShowsUpdateBadge: Bool {
        sparkleUpdater.updateNeedsUserAction
    }

    var settingsFooterUpdateIsDownloaded: Bool {
        sparkleUpdater.updateStatus.readyToInstallVersion != nil
    }

    var settingsFooterActionEnabled: Bool {
        updateActionEnabled(for: sparkleUpdater.updateStatus)
    }

    /// Why the plain version line can't start a check right now, or nil. Only
    /// the capture-safety gate applies: a click during a background check
    /// still goes through, so the shared click path can park it.
    var settingsFooterVersionCheckBlockedHelp: String? {
        UpdateActionSafetyPolicy.captureSafetyHelp(
            state: updateActionSafetyState(for: sparkleUpdater.updateStatus.state),
            isCaptureActive: updateBlockedReason != nil
        )
    }

    var appStateFolder: URL {
        FileManager.default.transcriptedStateDir
    }

    var effectiveTranscriptionModel: TranscriptionModelChoice {
        TranscriptionModelPreferences.preferredModel()
    }

    var visibleTranscriptionModelChoices: [TranscriptionModelChoice] {
        TranscriptionModelChoice.allCases.filter { model in
            TranscriptionModelVisibilityPolicy.isVisible(
                model,
                selectedModel: preferredTranscriptionModel,
                isLocallyInstalled: { variant in
                    ModelCacheInventory.activeParakeetModelDirectory(variant: variant) != nil
                }
            )
        }
    }

    /// Only script-installed models can be missing; downloaded ones count as present.
    func isLocalModelInstalled(_ model: TranscriptionModelChoice) -> Bool {
        guard let variant = model.parakeetVariant, variant.isLocalInstallOnly else { return true }
        return ModelCacheInventory.activeParakeetModelDirectory(variant: variant) != nil
    }

    struct VoiceModelStatus: Identifiable {
        let model: TranscriptionModelChoice
        let state: ParakeetModelState
        let title: String
        let card: FirstRunModelCardState

        var id: TranscriptionModelChoice { model }
    }

    var voiceModelStatuses: [VoiceModelStatus] {
        func status(for model: TranscriptionModelChoice, state: ParakeetModelState, title: String) -> VoiceModelStatus {
            let card = FirstRunExperience.modelCard(
                for: state, model: model, isLocallyInstalled: isLocalModelInstalled(model)
            )
            return VoiceModelStatus(model: model, state: state, title: title, card: card)
        }

        let separateMeetingState = sttRouter.separateMeetingModelState
        let dictation = status(
            for: sttRouter.selectedModel,
            state: sttRouter.modelDownloadState,
            title: separateMeetingState == nil ? "Voice model files" : "Dictation model files"
        )
        guard let separateMeetingState else { return [dictation] }
        return [dictation, status(
            for: sttRouter.selectedMeetingModel,
            state: separateMeetingState,
            title: "Meeting model files"
        )]
    }

    func modelStatusAction(for status: VoiceModelStatus) -> VoiceModelStatusAction? {
        // Only an idle or failed script-installed model needs the install
        // check; skip the disk walk in every other state.
        let needsInstallCheck: Bool
        switch status.state {
        case .notLoaded, .failed: needsInstallCheck = true
        case .downloading, .cached, .loading, .ready: needsInstallCheck = false
        }
        return FirstRunExperience.modelStatusAction(
            for: status.state,
            model: status.model,
            isLocallyInstalled: needsInstallCheck ? isLocalModelInstalled(status.model) : true
        )
    }

    func modelDownloadActionTitle(for status: VoiceModelStatus) -> String? {
        modelStatusAction(for: status)?.title
    }

    func modelDownloadAction(for status: VoiceModelStatus, page: TranscriptedSettingsPage = .general) -> (() -> Void)? {
        switch modelStatusAction(for: status) {
        case nil:
            return nil
        case .pickModel(let model, _):
            // A model this Mac can't run: switching is the only fix.
            return { updatePreferredTranscriptionModel(model, page: page) }
        case .load:
            return { loadVoiceModel(status.model, page: page) }
        }
    }

    func loadVoiceModel(_ model: TranscriptionModelChoice, page: TranscriptedSettingsPage = .general) {
        trackSettingsAction("download_model", page: page)
        Task { @MainActor in
            if model == sttRouter.selectedModel {
                await sttRouter.initializeSelectedModelInBackground()
            } else if model == sttRouter.selectedMeetingModel {
                await sttRouter.initialize(model: model)
            }
        }
    }

    var missingRequiredPermissions: [TranscriptedPermissionKind] {
        TranscriptedPermissionKind.requiredForCurrentUse(
            dictationShortcutsEnabled: dictationShortcutsEnabled
        ).filter { kind in
            !(permissionStates[kind] ?? false)
        }
    }

    var isUsingDefaultCaptureLibrary: Bool {
        captureLibraryURL.standardizedFileURL == FileManager.default.transcriptedDefaultCaptureLibraryDir.standardizedFileURL
    }

    var crashReportingFootnote: String {
        if CrashReporter.isAvailable {
            return crashReportingEnabled
                ? "On. Sends scrubbed crash and error data to Sentry."
                : "Off. Crash and error details stay on this Mac."
        }
        return "Sentry is not configured in this build. Reports stay local."
    }

    var analyticsFootnote: String {
        if AnalyticsReporter.isAvailable {
            return anonymousAnalyticsEnabled
                ? "On. Sends only allowlisted anonymous product events."
                : "Off. No anonymous usage stats leave this Mac."
        }
        return "PostHog is not configured in this build. Usage stats stay off."
    }

    func tone(for tone: FirstRunModelCardState.Tone) -> SettingsStatusCard.Tone {
        switch tone {
        case .ready:
            return .ready
        case .working:
            return .working
        case .failed:
            return .caution
        }
    }

    /// Whether the live transcription activity card represents in-flight work
    /// that the user can explicitly cancel (an imported-audio copy or a running
    /// transcription), as opposed to a finished/failed state.
    var homeTranscriptionActivityIsCancellable: Bool {
        switch meetingSession.displayStatus {
        case .gettingReady, .transcribing, .finishing:
            return true
        case .idle, .transcriptSaved, .discardedAccidentalStart, .skippedLowSpeech, .failed:
            return false
        }
    }

    var homeTranscriptionActivity: HomeTranscriptionActivityPresentation? {
        return HomeTranscriptionActivityPresentation.make(
            sessionState: meetingSession.state,
            displayStatus: meetingSession.transcriptionStatus,
            warmupStatus: meetingSession.warmupStatus,
            lastSavedTitle: meetingSession.lastSavedTitle,
            lastSavedTranscriptURL: meetingSession.lastSavedTranscriptURL
        )
    }

    func refreshState() {
        refreshPermissions()
        refreshStoragePaths()
        refreshRecentCaptures(force: true)
        refreshShortcutState()
        refreshDockVisibility()
        refreshLaunchAtLoginState()
        // No speakers refresh here: this only runs for a new presentation, and
        // `present()` has just started one. Asking again while it runs queued
        // a second full transcript scan.
        // Merges only what changed, so row ids (and the past-meetings Undo
        // keyed to them) survive a refresh.
        reloadCustomDictionaryIfChangedElsewhere()
        preferredTranscriptionModel = TranscriptionModelPreferences.preferredModel()
        // Sizes measured in an earlier presentation can be stale (a model
        // downloaded or removed since). The first measure stays lazy: Storage
        // asks for it when it appears.
        if modelCacheSnapshot != nil {
            refreshModelCacheSnapshot()
        }
        uiSoundsEnabled = UISoundPreferences.isEnabled()
        meetingMicProcessingMode = MicrophoneProcessingPreferences.mode()
        showsMicBoostMigrationNote = MicrophoneProcessingPreferences.showsBoostMigrationNote()
        showsDictationKeyMovedNotice = DictationShortcutUpgrade.showsMovedToRightOptionNotice()
        micBoostHintsHiddenThrough = MicrophoneProcessingPreferences.micBoostHintsHiddenThrough()
        useSystemMeetingMicrophone = MeetingMicrophonePreferences.usesSystemInput()
        pinnedMicrophoneRecorderOn = PinnedMicrophoneCapturePreferences.isEnabled()
        microphoneChoice = MicrophoneChoicePreferences.choice()
        // A mic plugged in since the last open shows up without Refresh.
        // CoreAudio device enumeration only; no engine or inputNode.
        refreshDictationInputCandidates()
        keepRecommendedMicrophoneActive = DictationPersistentInputPreferences.isEnabled()
        splitLocalSpeakersEnabled = LocalSpeakerPreferences.isEnabled()
        dictationShortcutsEnabled = HotkeyPreferences.dictationShortcutsEnabled()
        dictationKeyBehavior = HotkeyPreferences.dictationKeyBehavior()
        refreshAutoEnterPreferences(includeCandidates: pageShowsAutoEnterSettings(navigation.selectedPage))
        crashReportingEnabled = CrashReportingPreferences.isEnabled()
        anonymousAnalyticsEnabled = AnalyticsPreferences.isEnabled()
        // "Sent" promises the report ID goes along with Email support, which
        // stops after an hour.
        diagnosticsActionStatus = diagnosticsActionStatus?.current(at: Date())
        if case .unknown = sparkleUpdater.updateStatus.state {
            sparkleUpdater.refreshUpdateStatusForDisplay()
        }
    }

    func trackSettingsAction(_ actionID: String, page: TranscriptedSettingsPage? = nil) {
        AnalyticsReporter.track(
            "settings_action_clicked",
            properties: [
                "action_id": actionID,
                "page_id": (page ?? navigation.selectedPage).analyticsValue,
            ]
        )
    }

    func trackSettingsToggle(_ settingID: String, enabled: Bool, page: TranscriptedSettingsPage? = nil) {
        AnalyticsReporter.track(
            "settings_toggle_changed",
            properties: [
                "enabled": enabled ? "true" : "false",
                "page_id": (page ?? navigation.selectedPage).analyticsValue,
                "setting_id": settingID,
            ]
        )
    }

    func trackPermissionCTA(_ kind: TranscriptedPermissionKind) {
        AnalyticsReporter.track(
            "settings_permission_cta_clicked",
            properties: [
                "page_id": navigation.selectedPage.analyticsValue,
                "permission_kind": kind.analyticsValue,
                "prior_status": permissionStates[kind] == true ? "ready" : "pending",
            ]
        )
    }

    func trackSettingsFeatureDiscovery(for page: TranscriptedSettingsPage, source: String) {
        guard let featureArea = settingsDiscoveryFeatureArea(for: page) else { return }

        FeatureDiscoveryTelemetry.trackIfNeeded(
            featureArea: featureArea,
            pageID: page.analyticsValue,
            source: source
        )
    }

    private func settingsDiscoveryFeatureArea(for page: TranscriptedSettingsPage) -> FeatureDiscoveryTelemetry.FeatureArea? {
        switch page {
        case .today, .home, .files, .dictations:
            return .localArtifactActions
        case .people:
            return .speakerReview
        case .connectAgent:
            return .agentSetup
        case .writing:
            // No discovery area for Writing yet; its page views still
            // arrive as `settings_page_viewed` with page_id `writing`.
            return nil
        case .general:
            // The combined settings page spans capture-library, update, and
            // permission surfaces; no single discovery area fits it.
            return nil
        }
    }

    func refreshPermissions() {
        permissionStates = PermissionSnapshot.current()
        revalidateSystemAudioPermissionForStatusSurfaces()
    }

    private func revalidateSystemAudioPermissionForStatusSurfaces() {
        SystemAudioPermissionRevalidator.revalidateForStatusSurfaces(
            task: $permissionRevalidationTask
        ) {
            permissionStates = PermissionSnapshot.current()
        }
    }

    func refreshStoragePaths() {
        captureLibraryURL = FileManager.default.transcriptedCaptureLibraryDir
        unavailableCaptureLibraryPath = TranscriptedStoragePreferences.unavailableCustomCaptureLibraryPath()
    }

    func refreshModelCacheSnapshot() {
        // Free up space publishes its own measure once it's done; one taken
        // mid-removal would count files that are about to go.
        guard !modelCacheLoading, !modelCacheCleanupInProgress else { return }
        modelCacheLoading = true
        let revision = modelCacheSnapshotOrder.beginRead()

        Task.detached(priority: .utility) {
            let snapshot = ModelCacheInventory.snapshot()
            await MainActor.run {
                // A cleanup that started after this read has a newer measure.
                if modelCacheSnapshotOrder.accept(revision) {
                    modelCacheSnapshot = snapshot
                }
                modelCacheLoading = false
            }
        }
    }

    func removeReclaimableModelCaches() {
        guard !modelCacheCleanupInProgress else { return }
        let activeModels = [effectiveTranscriptionModel, sttRouter.selectedModel, sttRouter.selectedMeetingModel]
        let includeWhisper = !activeModels.contains(where: \.isWhisper)
        let includeMeetingTitles = !MeetingTitlesController.shared.sharedModelIsInUse
        let includeAgentSearch = !AgentSearchModelController.shared.modelIsInUse
        let activeCohere = Set(activeModels.compactMap(\.cohereVariant))
        let cohereVariants = modelCacheSnapshot?.reclaimableCohereVariants(
            selected: activeCohere
        ) ?? []
        let router = sttRouter
        let revision = modelCacheSnapshotOrder.beginRead()
        modelCacheCleanupInProgress = true
        modelCacheCleanupStatus = nil
        modelCacheCleanupStatusDetails = nil

        Task.detached(priority: .utility) {
            do {
                let cachesResult = try ModelCacheInventory.removeReclaimableCaches(includeWhisper: includeWhisper)
                // Serialized with the titles download: turning the feature
                // back on meanwhile waits for this removal to finish.
                let titlesResult = includeMeetingTitles
                    ? try await MeetingTitlesController.shared.removeModelWhileOff()
                    : .empty
                // Serialized with the agent search download the same way, and
                // checked again now: an agent connected since the click keeps
                // the model.
                let agentSearchResult = includeAgentSearch
                    ? try await AgentSearchModelController.shared.removeModelWhileOff()
                    : .empty
                // Unused Cohere downloads go through the router, which refuses
                // one that was picked again or that a queued job is using.
                var cohereResult = ModelCacheCleanupResult.empty
                for variant in cohereVariants {
                    do {
                        // Credit what was actually freed, not the last scan:
                        // the row's Remove Download may have run since.
                        let removedBytes = try await router.removeCohereDownload(for: variant)
                        guard removedBytes > 0 else { continue }
                        cohereResult = cohereResult.merging(ModelCacheCleanupResult(
                            removedBytes: removedBytes,
                            removedNames: [variant.modelChoice.title]
                        ))
                    } catch is CohereNanoEngine.Failure {
                        continue
                    }
                }
                let result = cachesResult.merging(titlesResult).merging(agentSearchResult).merging(cohereResult)
                let snapshot = ModelCacheInventory.snapshot()
                await MainActor.run {
                    if modelCacheSnapshotOrder.accept(revision) {
                        modelCacheSnapshot = snapshot
                    }
                    modelCacheCleanupInProgress = false
                    if result.removedNames.isEmpty {
                        modelCacheCleanupStatus = "No reclaimable model cache needed removal."
                    } else {
                        let size = ModelCacheInventory.formattedByteCount(result.removedBytes)
                        modelCacheCleanupStatus = "Removed \(size) from \(result.removedNames.joined(separator: ", "))."
                    }
                }
            } catch {
                // A step may have removed files before a later one threw, so
                // measure again rather than keep showing bytes that are gone.
                let snapshot = ModelCacheInventory.snapshot()
                await MainActor.run {
                    if modelCacheSnapshotOrder.accept(revision) {
                        modelCacheSnapshot = snapshot
                    }
                    modelCacheCleanupInProgress = false
                    modelCacheCleanupStatus = SettingsActionFailureCopy.modelCacheRemoval
                    modelCacheCleanupStatusDetails = error.localizedDescription
                }
            }
        }
    }

    func applyAudioRetentionWindow(_ window: AudioRetentionWindow) {
        audioRetentionWindow = window
        trackSettingsAction("audio_retention_changed", page: .general)
        AudioStoragePreferences.setDeleteAudioAfter(window)
        Task.detached(priority: .utility) {
            // Fails closed: with the chosen library offline, nothing is pruned
            // in the default library instead.
            guard let meetings = MeetingStoragePaths.speakerReviewTranscriptsFolder else { return }
            let result = await MeetingAudioStorageManager.processExistingRetainedAudio(
                in: meetings,
                retentionWindow: window
            )
            // A retention change can create/recompress/prune retained audio across the
            // library; signal Home so cached audio URLs re-resolve from disk.
            await MainActor.run {
                if result.changedArtifacts {
                    CaptureLibraryChangeBroadcaster.shared.noteLibraryWideChange()
                }
                // "Don't keep" also takes meetings that are already done,
                // whatever their age (a no-op under any other setting).
                MeetingDontKeepAudioSweeper.shared.requestSweep(after: 0)
            }
        }
    }

    func applyDictationAudioKeepWindow(_ window: DictationAudioKeepWindow) {
        dictationAudioKeepWindow = window
        trackSettingsAction("dictation_audio_keep_changed", page: .general)
        AudioStoragePreferences.setDictationAudioKeepWindow(window)
        Task.detached(priority: .utility) {
            DictationAudioArchive.prune(window: window)
        }
    }

    /// App activation. A closed window skips the sweep (about 9 TCC reads on
    /// main per popover open); opening it runs the full `refreshState()`.
    func refreshAfterAppActivation() {
        guard !SettingsClosedWindowRefreshPolicy.activationRepeatsPresentation(
            presentedAt: navigation.lastPresentedAt,
            now: Date()
        ) else { return }
        let work = SettingsClosedWindowRefreshPolicy.appActivationWork(isWindowOpen: navigation.isWindowOpen)
        if work.permissions { refreshPermissions() }
        if work.recentCaptures {
            refreshRecentCaptures(reloadDashboard: work.dashboard, preservingVisibleState: true)
        }
        if work.shortcuts { refreshShortcutState() }
        // Coming back from Login Items should clear a stale approval or
        // failure line.
        if work.launchAtLogin { refreshLaunchAtLoginState() }
    }

    /// Files that arrive from outside the app (an archive extracted into the
    /// library, a sync client) post no notification, so the header counts and
    /// Stats would stay on their last read. The watch re-arms when the library
    /// moves (the `.task` id); a hidden window only marks the counts stale.
    /// The app's own writes are heard too but already re-read the library, so
    /// only bursts from outside refresh (one save, one read).
    func watchLibraryFolderForOutsideChanges() async {
        // Pure path math from the `.task` id: no disk access on the main actor,
        // and watching never creates the folders.
        let library = captureLibraryURL
        let folders = [FileManager.meetingsDirectory(in: library), FileManager.dictationsDirectory(in: library)]
        await LibraryOutsideChangeFilter.watch(folders: folders, within: library) { fromOutside in
            guard fromOutside else { return }
            refreshRecentCaptures(isLibraryChange: true, heardFromOutside: true)
        }
    }

    /// The app changed the library outside `refreshRecentCaptures` (a meeting
    /// going to the Trash): recount, and tell the folder watch it was ours.
    func noteLibraryChangeByApp() {
        libraryTotals.noteLibraryChange()
        NotificationCenter.default.post(name: .captureLibraryChangedByApp, object: nil)
    }

    func updateLibraryVisibility() {
        let shown = navigation.isWindowOpen
            && SettingsRecentCaptureRefreshPolicy.mode(for: navigation.selectedPage) == .homeDashboard
        homeViewModel.setShown(shown)
        // Meetings' and Dictations' header counts read only on a library
        // change, never on a page switch, an activation or a Writing save.
        libraryTotals.setShown(shown)
    }

    /// All-time counts for the Meetings and Dictations headers; nil until the
    /// first read finishes (no count while loading). A meeting whose delete
    /// still offers Undo is left out, as the list already hides it.
    var headerLibraryTotals: StatsLibraryTotals? {
        libraryTotals.totals(excludingMeetingIDs: Set(captureUndo.offers.map(\.id)))
    }

    /// Retained hidden pages invalidate lazily; presenting the window refreshes
    /// them once, while their last snapshot remains available for the first frame.
    func refreshRecentCaptures(
        force: Bool = false, reloadDashboard: Bool = true, isLibraryChange: Bool = false,
        preservingVisibleState: Bool = false, recountTotals: Bool = true, heardFromOutside: Bool = false
    ) {
        // Saves, deletes, restores and a new presentation can change the
        // counts; mark them stale before showing reads them. `recountTotals:
        // false` is for changes the counts already heard about (the model
        // observes `.dictationTranscriptDidSave` itself, and a meeting delete
        // recounts at trash time), so one change costs one read.
        if recountTotals, force || isLibraryChange { libraryTotals.noteLibraryChange() }
        // This change is the app's own and re-read here, so the folder watch
        // doesn't read it again when it hears the same write.
        if isLibraryChange, !heardFromOutside {
            NotificationCenter.default.post(name: .captureLibraryChangedByApp, object: nil)
        }
        updateLibraryVisibility()
        guard navigation.isWindowOpen else { return }
        if navigation.selectedPage == .today {
            todayViewModel.refresh(force: force)
        }
        guard reloadDashboard else { return }
        switch SettingsRecentCaptureRefreshPolicy.mode(for: navigation.selectedPage) {
        case .homeDashboard:
            // Saves cannot be dropped by the activation throttle. The model
            // coalesces them and retains one trailing read of the latest files.
            refreshHomeDashboard(
                force: force || isLibraryChange,
                preservingVisibleState: preservingVisibleState || isLibraryChange
            )
        case .none:
            break
        }
    }

    private func refreshHomeDashboard(force: Bool, preservingVisibleState: Bool) {
        let now = Date()
        guard SettingsRecentCaptureRefreshPolicy.shouldStartDashboardRefresh(
            for: navigation.selectedPage,
            force: force,
            isInFlight: homeDashboardRefreshInFlight,
            lastStartedAt: lastHomeDashboardRefreshStartedAt,
            now: now
        ) else {
            return
        }

        homeDashboardRefreshTask?.cancel()
        let generation = homeDashboardRefreshGeneration.begin()
        lastHomeDashboardRefreshStartedAt = now
        homeDashboardRefreshInFlight = true
        if preservingVisibleState {
            homeViewModel.refreshAfterCaptureArtifactsChanged()
        } else {
            homeViewModel.refresh()
        }

        homeDashboardRefreshTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled, homeDashboardRefreshGeneration.finishIfCurrent(generation) else { return }
            homeDashboardRefreshInFlight = false
            homeDashboardRefreshTask = nil
        }
    }

    func refreshShortcutState() {
        dictationShortcutsEnabled = HotkeyPreferences.dictationShortcutsEnabled()
        dictationKeyBehavior = HotkeyPreferences.dictationKeyBehavior()
        dictationTriggerSystemWarning = PhysicalDictationTriggerPreferences.functionKeyConflictWarning(
            for: PhysicalDictationTriggerPreferences.pushToTalkBinding()
        )
        showsDictationKeyMovedNotice = DictationShortcutUpgrade.showsMovedToRightOptionNotice()
    }

    func refreshDockVisibility() {
        showTranscriptedInDock = DockVisibilityPreferences.isVisible()
    }

    /// Runs on every app activation, so the status read stays off main. A
    /// newer read or a toggle bumps the generation, so a stale reply is dropped.
    func refreshLaunchAtLoginState() {
        launchAtLoginReadGeneration += 1
        let generation = launchAtLoginReadGeneration
        Task { @MainActor in
            let state = await LaunchAtLoginController.readState()
            guard generation == launchAtLoginReadGeneration else { return }
            launchAtLogin = state
            launchAtLoginFailureMessage = nil
        }
    }

    /// The login-item change runs off main, queued behind any pending
    /// onboarding register. The switch moves now; a failure puts it back
    /// unless a newer toggle has already replaced this one.
    func updateLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginReadGeneration += 1
        let generation = launchAtLoginReadGeneration
        let previousValue = launchAtLogin.isEnabled
        launchAtLogin.isEnabled = enabled
        trackSettingsToggle("launch_at_login", enabled: enabled, page: .general)

        Task { @MainActor in
            do {
                try await LaunchAtLoginController.setEnabled(enabled)
                guard generation == launchAtLoginReadGeneration else { return }
                refreshLaunchAtLoginState()
            } catch {
                // The raw error is captured to telemetry; the inline copy
                // under the switch stays generic.
                EventReporter.shared.capture(
                    level: .warning,
                    engine: "app",
                    event: "launch_at_login_update_failed",
                    message: error.localizedDescription
                )
                let state = await LaunchAtLoginController.readState()
                guard generation == launchAtLoginReadGeneration else { return }
                launchAtLogin.isEnabled = previousValue
                launchAtLogin.statusDescription = SettingsActionFailureCopy.launchAtLogin
                launchAtLoginFailureMessage = state.isUnavailable
                    ? SettingsActionFailureCopy.launchAtLoginUnavailable
                    : SettingsActionFailureCopy.launchAtLogin
            }
        }
    }
}
