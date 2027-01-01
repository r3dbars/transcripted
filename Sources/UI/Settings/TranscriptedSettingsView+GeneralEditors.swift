import AppKit
import Observation
import SwiftUI
import TranscriptedCore
import UniformTypeIdentifiers

extension TranscriptedSettingsView {
    var generalPage: some View {
        let modelNeedsAttention = generalModelNeedsAttention
        let permissionsNeedAttention = !missingRequiredPermissions.isEmpty
        return GeneralSettingsPage(
            dictationCleanupEnabled: persistedSettingsBinding(
                $dictationCleanupEnabled,
                persist: { DictationCleanupPreferences.setEnabled($0) },
                track: { trackSettingsToggle("dictation_cleanup", enabled: $0, page: .general) }
            ),
            dictationSmartCleanupEnabled: persistedSettingsBinding(
                $dictationSmartCleanupEnabled,
                persist: { DictationCleanupPreferences.setSmartCleanupEnabled($0) },
                track: { trackSettingsToggle("dictation_smart_cleanup", enabled: $0, page: .general) }
            ),
            autoDetectCallsEnabled: persistedSettingsBinding(
                $autoDetectCallsEnabled,
                persist: { AutoCallDetectionPreferences.setEnabled($0) },
                track: { trackSettingsToggle("auto_call_detection", enabled: $0, page: .general) }
            ),
            showsPermissionsUpTop: permissionsNeedAttention,
            showsModelUpTop: modelNeedsAttention,
            meetingLanguageModel: preferredTranscriptionModel,
            dictationKeyEditor: { generalDictationKeyEditor },
            microphoneEditor: { generalBluetoothMicEditor },
            autoSendEditor: { generalAutoSendEditor },
            meetingsKeyEditor: { generalMeetingsKeyEditor },
            libraryEditor: { storagePage },
            privacyEditor: { generalReportingEditor },
            permissionsEditor: { generalPermissionsEditor },
            modelEditor: { generalModelSettingsEditor },
            onJump: { settingsScrollTargetID = $0 },
            additionalSettings: {
                generalAdvancedSection(
                    showsPermissions: !permissionsNeedAttention,
                    showsModel: !modelNeedsAttention
                )
            }
        )
        .confirmationDialog(
            AutoRecordDetectedCallsConsentPolicy.title,
            isPresented: $confirmsAutoRecordConsent,
            titleVisibility: .visible
        ) {
            Button(AutoRecordDetectedCallsConsentPolicy.confirmTitle) {
                AutoRecordDetectedCallsPreferences.acknowledgeConsent()
                autoRecordDetectedCallsEnabled = true
                trackSettingsToggle("auto_record_detected_calls", enabled: true, page: .general)
                AutoRecordDetectedCallsPreferences.setEnabled(true)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(AutoRecordDetectedCallsConsentPolicy.message)
        }
        .sheet(isPresented: $showCorrectionsSheet) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Corrections")
                        .textRole(.heading)
                    Spacer()
                    Button("Done") { showCorrectionsSheet = false }
                        .buttonStyle(.transcriptedPrimary)
                        .keyboardShortcut(.defaultAction)
                }
                ScrollView {
                    generalCorrectionsEditor
                        .padding(.bottom, 8)
                }
            }
            .padding(20)
            .frame(width: 560, height: 480)
            .background(LibraryTokens.contentBackground)
            .transcriptedRootTint()
        }
    }

    var generalModelSettingsEditor: some View {
        let usesSeparateDictationModel = sttRouter.selectedModel != sttRouter.selectedMeetingModel
        let statuses = voiceModelStatuses.filter { $0.card.tone != .ready || $0.card.progress != nil }
        return VStack(alignment: .leading, spacing: 0) {
            SettingsControlRow(
                title: "Voice model",
                info: GeneralInfo(
                    title: "Voice model",
                    message: usesSeparateDictationModel
                        ? "Your earlier Cohere Nano choice still applies to dictation. Changing the Voice model applies your new choice to dictation, meetings and imported files."
                        : "Every voice model runs on this Mac and is used for dictation, meetings and imported files. Parakeet V3 is the default for English. TinyASR is an option for Spanish, Italian and Portuguese. Whisper covers more languages. Cohere Nano handles 14 languages; Cohere Transcribe 2B is Cohere's most accurate model, best on non-English and mixed-language speech in those 14 languages, slower, and needs more memory (\(TranscriptionModelVisibilityPolicy.cohereTranscribe2BMinimumMemoryGB) GB+). Cohere models download when you pick them."
                ),
                automationIdentifier: "transcripted.settings.general.model",
                showsDivider: !statuses.isEmpty || usesSeparateDictationModel
            ) {
                Picker("Voice model", selection: Binding(
                    get: { preferredTranscriptionModel },
                    set: { updatePreferredTranscriptionModel($0, page: .general) }
                )) {
                    ForEach(visibleTranscriptionModelChoices) { model in
                        Text(model.title).tag(model)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            }

            if usesSeparateDictationModel {
                SettingsControlRow(title: "Dictation uses Cohere Nano", showsDivider: !statuses.isEmpty) {
                    SettingsInlineActionButton(title: "Use Voice Model") {
                        updatePreferredTranscriptionModel(sttRouter.selectedMeetingModel, page: .general)
                    }
                }
            }

            // Only surface model-file state when something needs attention or
            // is in flight; a healthy ready state stays quiet.
            ForEach(statuses) { status in
                SettingsStatusCard(
                    title: status.title,
                    status: status.card.status,
                    detail: status.card.detail,
                    tone: tone(for: status.card.tone),
                    progress: status.card.progress,
                    actionTitle: modelStatusAction(for: status)?.title,
                    action: modelDownloadAction(for: status, page: .general)
                )
                .padding(14)
            }

            // Counts partial downloads too, so a cancelled one can be cleared.
            ForEach(CohereModelVariant.allCases) { variant in
                if sttRouter.selectedModel != variant.modelChoice,
                   sttRouter.selectedMeetingModel != variant.modelChoice,
                   sttRouter.cohereBytesOnDisk(for: variant) > 0 {
                    CohereNanoDownloadRow(router: sttRouter, variant: variant, onRemoved: { refreshModelCacheSnapshot() })
                }
            }
        }
    }

    // Speaker matching: who's-who behavior for meetings. The call-audio voiceprint
    // (ReDimNet2) is always on now, so the only choice left here is the room split.
    var generalSpeakerMatchingEditor: some View {
        VStack(alignment: .leading, spacing: 0) {
            GeneralToggleRow(
                title: "People in the room",
                isOn: persistedSettingsBinding(
                    $splitLocalSpeakersEnabled,
                    persist: { LocalSpeakerPreferences.setEnabled($0) },
                    track: { trackSettingsToggle("local_speaker_split", enabled: $0, page: .general) }
                ),
                help: splitLocalSpeakersEnabled ? "Name voices sharing this Mac's mic." : "Your mic stays labeled You.",
                info: GeneralInfo(
                    title: "People in the room",
                    message: "Asks you to name the voices your mic picked up in a shared room. Off keeps your mic labeled \"You\"."
                ),
                automationIdentifier: "transcripted.settings.general.people-in-room",
                showsDivider: false
            )
        }
    }

    /// Which mic rows show; the rules live in `MicrophoneSettingsPolicy`.
    var microphoneSettingsRows: MicrophoneSettingsRows {
        MicrophoneSettingsPolicy.rows(
            recorderOn: pinnedMicrophoneRecorderOn,
            usesAppleVoiceProcessing: meetingMicProcessingMode.usesAppleVoiceProcessing
        )
    }

    @ViewBuilder
    private var generalBluetoothMicEditor: some View {
        let rows = microphoneSettingsRows
        if rows.showsMicrophoneChoicePicker {
            VStack(alignment: .leading, spacing: 0) {
                generalMicrophoneChoiceEditor
                // Apple voice processing keeps dictation off the recorder, so
                // this toggle's Mac-wide switch is still what keeps it off
                // AirPods (`DictationPersistentInputPreferences.recorderReplacesToggle`).
                if rows.showsFasterBluetoothDictationToggle {
                    generalFasterBluetoothDictationToggle
                }
            }
        } else {
            generalFasterBluetoothDictationEditor
        }
    }

    /// The one mic setting for dictation and meetings, shown while the Mac
    /// mic recorder is on. It replaces Faster Bluetooth dictation, its mic
    /// picker, and meetings' "Use Mac-selected microphone".
    private var generalMicrophoneChoiceEditor: some View {
        SettingsControlRow(
            title: "Microphone",
            info: GeneralInfo(
                title: "Microphone",
                message: "Used for dictation and meetings. Automatic skips AirPods and uses your Mac's mic, so your AirPods keep sounding good. Pick a mic to always use it."
            ),
            automationIdentifier: "transcripted.settings.general.microphone"
        ) {
            HStack(spacing: 8) {
                Picker("Microphone", selection: persistedSettingsBinding(
                    $microphoneChoice,
                    persist: { MicrophoneChoicePreferences.setChoice($0) },
                    track: { trackSettingsAction("change_microphone_choice_\($0.analyticsValue)", page: .general) },
                    sideEffect: { preferredDictationInputUID = $0.deviceUID ?? preferredDictationInputUID }
                )) {
                    let options = MicrophoneSettingsPolicy.pickerOptions(
                        candidates: preferredDictationInputCandidates.map { (uid: $0.uid, name: $0.name) },
                        selection: microphoneChoice
                    )
                    ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                        switch option {
                        case .automatic:
                            Text("Automatic").tag(MicrophoneChoice.automatic)
                        case let .device(uid, name):
                            Text(name).tag(MicrophoneChoice.device(uid: uid))
                        case let .savedDeviceNotConnected(uid):
                            Text("Saved mic (not connected)").tag(MicrophoneChoice.device(uid: uid))
                        case .divider:
                            Divider()
                        case .macOSInput:
                            Text("Same as macOS Sound settings").tag(MicrophoneChoice.macOSInput)
                        }
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()

                SettingsInlineActionButton(title: "Refresh", symbolName: "arrow.clockwise") {
                    trackSettingsAction("refresh_dictation_microphones", page: .general)
                    refreshDictationInputCandidates()
                }
            }
        }
    }

    private var generalFasterBluetoothDictationToggle: some View {
        GeneralToggleRow(
            title: "Faster Bluetooth dictation",
            isOn: persistedSettingsBinding(
                $keepRecommendedMicrophoneActive,
                persist: { DictationPersistentInputPreferences.setEnabled($0) },
                track: { trackSettingsToggle("keep_recommended_microphone_active", enabled: $0, page: .general) }
            ),
            help: keepRecommendedMicrophoneActive ? "Preferred mic stays selected Mac-wide." : "macOS picks the mic per dictation.",
            info: GeneralInfo(
                title: "Faster Bluetooth dictation",
                message: "Keeps your preferred microphone selected Mac-wide while Transcripted is open, so Bluetooth dictation starts instantly. It never records while idle."
            ),
            automationIdentifier: "transcripted.settings.general.bluetooth-dictation"
        )
    }

    private var generalFasterBluetoothDictationEditor: some View {
        VStack(alignment: .leading, spacing: 0) {
            generalFasterBluetoothDictationToggle

            SettingsControlRow(
                title: "Microphone",
                info: GeneralInfo(
                    title: "Microphone",
                    message: "Used while Faster Bluetooth dictation is on. Automatic picks the best non-Bluetooth microphone."
                )
            ) {
                HStack(spacing: 8) {
                    Picker("Microphone", selection: persistedSettingsBinding(
                        $preferredDictationInputUID,
                        persist: { DictationPersistentInputPreferences.setPreferredDeviceUID($0) },
                        track: { _ in trackSettingsAction("change_preferred_dictation_microphone", page: .general) }
                    )) {
                        Text("Automatic").tag(String?.none)
                        ForEach(preferredDictationInputCandidates, id: \.id) { device in
                            Text(device.name).tag(device.uid)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                    .disabled(!keepRecommendedMicrophoneActive)

                    SettingsInlineActionButton(title: "Refresh", symbolName: "arrow.clockwise") {
                        trackSettingsAction("refresh_dictation_microphones", page: .general)
                        refreshDictationInputCandidates()
                    }
                }
            }
        }
    }

    /// Per-app Auto Enter. The send key and app list appear while Auto-send is on.
    private var generalAutoSendEditor: some View {
        let apps = mergedAutoSendApps
        let allowedCount = autoEnterAllowedBundleIDs.count
        let visibleAppLimit = 4
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                GeneralTitleLabel(
                    title: "Auto-send",
                    info: GeneralInfo(
                        title: "Auto-send",
                        message: "Presses the send key after pasting, only in the apps you turn on."
                    )
                )
                Spacer(minLength: 10)
                Text(autoSendSummary(enabled: autoEnterEnabled, allowedCount: allowedCount))
                    .font(LibraryTokens.meta)
                    .monospacedDigit()
                    .foregroundStyle(LibraryTokens.ink2)
                    .lineLimit(1)
                Toggle("Auto-send", isOn: persistedSettingsBinding(
                    $autoEnterEnabled,
                    persist: { DictationAutoSendPreferences.setEnabled($0) },
                    track: { trackSettingsToggle("auto_send", enabled: $0, page: .general) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.regular)
                .help(autoEnterEnabled ? "Sends \(autoEnterKey.title) after pasting in chosen apps." : "Dictation only pastes text.")
                .accessibilityLabel(Text("Auto-send"))
                .accessibilityValue(Text(autoEnterEnabled ? "On" : "Off"))
                .accessibilityIdentifier("transcripted.settings.general.auto-send")
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .overlay(alignment: .bottom) {
                if autoEnterEnabled { SettingsRowHairline() }
            }

            if autoEnterEnabled {
                VStack(alignment: .leading, spacing: 0) {
                    SettingsControlRow(title: "Send key") {
                        Picker("Send key", selection: persistedSettingsBinding(
                            $autoEnterKey,
                            persist: { DictationAutoSendPreferences.setSendKey($0) },
                            track: { _ in trackSettingsAction("change_auto_send_key", page: .general) }
                        )) {
                            ForEach(DictationAutoSendKey.allCases) { key in
                                Text(key.title).tag(key)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                    }

                    // One list backs one preference: every app Transcripted
                    // knows about (allowed apps plus running candidates), a
                    // switch each. Add… allows one that isn't running.
                    SettingsControlRow(
                        title: "Apps",
                        info: GeneralInfo(
                            title: "Apps",
                            message: "Turn on a running app below, or use Add… for one that isn't open."
                        ),
                        showsDivider: !apps.isEmpty
                    ) {
                        HStack(spacing: 8) {
                            SettingsInlineActionButton(title: "Refresh") {
                                trackSettingsAction("refresh_auto_send_apps", page: .general)
                                refreshAutoEnterAppCandidates()
                            }
                            SettingsInlineActionButton(title: "Add…", symbolName: "plus") {
                                trackSettingsAction("add_auto_send_app", page: .general)
                                chooseAutoEnterApp(page: .general)
                            }
                        }
                    }

                    if !apps.isEmpty {
                        let appRows = VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(apps.enumerated()), id: \.element.bundleID) { index, app in
                                GeneralToggleRow(
                                    title: app.name,
                                    isOn: Binding(
                                        get: { autoEnterAllowedBundleIDs.contains(app.bundleID) },
                                        set: { isAllowed in
                                            setAutoEnterApp(app.bundleID, isAllowed: isAllowed, page: .general)
                                        }
                                    ),
                                    help: "Allow Transcripted to send \(autoEnterKey.title) after pasting into \(app.name).",
                                    showsDivider: index < apps.count - 1
                                )
                            }
                        }
                        if apps.count > visibleAppLimit {
                            ScrollView {
                                appRows
                            }
                            .frame(height: CGFloat(visibleAppLimit) * 44)
                            .accessibilityLabel(Text("Auto-send apps"))
                        } else {
                            appRows
                        }
                    }
                }
                .padding(.leading, 12)
            }
        }
    }

    private func autoSendSummary(enabled: Bool, allowedCount: Int) -> String {
        guard enabled else { return "Off" }
        switch allowedCount {
        case 0: return "No apps yet"
        case 1: return "In 1 app"
        default: return "In \(allowedCount) apps"
        }
    }

    /// Union of the persisted allow-list and the currently running app
    /// candidates, so allowed-but-not-running apps stay visible and running
    /// apps can be allowed with one toggle.
    private var mergedAutoSendApps: [(bundleID: String, name: String)] {
        var ids = Set(autoEnterAllowedBundleIDs)
        ids.formUnion(autoEnterAppCandidates.map(\.bundleID))
        return ids
            .map { (bundleID: $0, name: autoEnterDisplayName(for: $0)) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var generalPermissionsEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(TranscriptedPermissionKind.allCases) { kind in
                PermissionStatusRow(
                    kind: kind,
                    granted: permissionStates[kind] ?? false,
                    systemAudioStatusIsLive: permissionStates.systemAudioStatusIsLive,
                    calendarAccessBlocked: permissionStates.calendarAccessBlocked
                ) {
                    trackPermissionCTA(kind)
                    Task { @MainActor in
                        await TranscriptedPermissionAccess.requestAccessOrOpenSettings(for: kind)
                        refreshPermissions()
                    }
                }
            }
        }
        .padding(14)
    }

    var generalMicProcessingEditor: some View {
        VStack(alignment: .leading, spacing: 0) {
            generalMicProcessingPicker
            if showsMicBoostMigrationNote {
                // "OK" as well as any pick: re-picking the mode the menu
                // already shows may not call the binding at all.
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(MicrophoneProcessingPreferences.boostMigrationNote)
                        .font(LibraryTokens.meta)
                        .foregroundStyle(LibraryTokens.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("transcripted.settings.meeting-mic-processing-boost-note")
                    Spacer(minLength: 0)
                    Button("Dismiss") {
                        MicrophoneProcessingPreferences.dismissBoostMigrationNote()
                        showsMicBoostMigrationNote = false
                    }
                    .buttonStyle(.transcriptedQuiet)
                    .controlSize(.small)
                    .accessibilityIdentifier("transcripted.settings.meeting-mic-processing-boost-note-dismiss")
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }
        }
    }

    private var generalMicProcessingPicker: some View {
        SettingsControlRow(
            title: "Mic processing",
            info: GeneralInfo(
                title: "Mic processing",
                message: "Software autogain evens out quiet meeting mics. Off records exactly what your mic hears. Apple voice processing also applies to dictation."
            ),
            showsDivider: false
        ) {
            Picker("Mic processing", selection: persistedSettingsBinding(
                $meetingMicProcessingMode,
                persist: { MicrophoneProcessingPreferences.setMode($0) },
                track: { trackSettingsToggle("meeting_mic_processing_\($0.rawValue)", enabled: true, page: .general) },
                sideEffect: { _ in
                    // With the recorder on, voice processing decides whether
                    // Faster Bluetooth dictation is still in effect.
                    keepRecommendedMicrophoneActive = DictationPersistentInputPreferences.isEnabled()
                    DictationPersistentInputPreferences.effectiveStateMayHaveChanged()
                }
            )) {
                ForEach(MicrophoneProcessingMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
            .accessibilityIdentifier("transcripted.settings.meeting-mic-processing")
        }
    }

    private var generalReportingEditor: some View {
        VStack(alignment: .leading, spacing: 0) {
            GeneralToggleRow(
                title: "Crash reports",
                isOn: persistedSettingsBinding(
                    $crashReportingEnabled,
                    persist: { CrashReportingPreferences.setEnabled($0) },
                    track: { trackSettingsToggle("crash_reporting", enabled: $0, page: .general) },
                    sideEffect: { _ in
                        CrashReporter.applySessionTrackingPreference()
                        diagnosticsActionStatus = nil
                    }
                ),
                help: crashReportingFootnote,
                info: GeneralInfo(
                    title: "Crash reports",
                    message: CrashReporter.isAvailable
                        ? "Scrubbed crash and error reports. Never transcripts, audio, names, emails or file paths."
                        : crashReportingFootnote
                ),
                automationIdentifier: "transcripted.settings.general.crash-reports",
                isEnabled: CrashReporter.isAvailable
            )

            GeneralToggleRow(
                title: "Usage stats",
                // Hand-written, not persistedSettingsBinding: AnalyticsReporter.trackEvent
                // drops any event fired while AnalyticsPreferences reads disabled, so the
                // "anonymous_analytics" transition event itself needs asymmetric ordering —
                // opt-in must persist before tracking so the transition event isn't dropped;
                // opt-out must track first (while still enabled) for the same reason.
                isOn: Binding(
                    get: { anonymousAnalyticsEnabled },
                    set: { newValue in
                        anonymousAnalyticsEnabled = newValue
                        if newValue {
                            RetentionTelemetry.setAnalyticsEnabled(true)
                            trackSettingsToggle("anonymous_analytics", enabled: true, page: .general)
                        } else {
                            // Opt-out must track first, while still enabled — but
                            // track only enqueues onto the delivery queue, which
                            // re-reads the preference on the far side, so the flip
                            // below used to discard this capture before it was ever
                            // processed. Drain first so the one metric this ordering
                            // exists for actually leaves. During the launch quiet
                            // period it only reaches the buffer, which the opt-out
                            // then clears, so an opt-out in the first 5 minutes
                            // isn't counted. That's on purpose: nothing may leave
                            // early, and dropping it is the private outcome.
                            trackSettingsToggle("anonymous_analytics", enabled: false, page: .general)
                            AnalyticsReporter.drainPendingTrackCalls()
                            RetentionTelemetry.setAnalyticsEnabled(false)
                        }
                        diagnosticsActionStatus = nil
                    }
                ),
                help: analyticsFootnote,
                info: GeneralInfo(
                    title: "Usage stats",
                    message: AnalyticsReporter.isAvailable
                        ? "Anonymous counts of which features get used. Never recordings, words, titles, names or email."
                        : analyticsFootnote
                ),
                automationIdentifier: "transcripted.settings.general.usage-stats",
                showsDivider: false,
                isEnabled: AnalyticsReporter.isAvailable
            )
        }
    }

    private var generalCorrectionsEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Add the mistake on the left and the fix on the right.")
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)

            if let customDictionaryNote {
                Text(customDictionaryNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    Text("Mistake")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Text("Fix")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    // Same width as each row's remove button, so the columns line up.
                    Color.clear
                        .frame(width: LibraryTokens.minimumHitTarget, height: 1)
                }

                let pastRowsByID = Dictionary(
                    pastMeetingsRows.map { ($0.id, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                ForEach(customDictionaryRows) { row in
                    CorrectionEditorRow(
                        spoken: Binding(
                            get: { row.spoken },
                            set: { updateCorrectionSpoken($0, for: row.id) }
                        ),
                        replacement: Binding(
                            get: { row.replacement },
                            set: { updateCorrectionReplacement($0, for: row.id) }
                        ),
                        onRemove: {
                            trackSettingsAction("remove_correction", page: .general)
                            removeCorrectionRow(row.id)
                        }
                    )
                    pastMeetingsLine(for: pastRowsByID[row.id] ?? DictionaryPastMeetingsRow(id: row.id, entry: nil))
                }

                ForEach(pastMeetingsModel.earlierFixes) { fix in
                    DictionaryPastMeetingsLine(
                        state: fix.lineState,
                        onFix: {},
                        onUndo: {
                            trackSettingsAction("undo_fix_past_meetings", page: .general)
                            pastMeetingsModel.undoEarlierFix(fix.entry)
                        }
                    )
                    .padding(.trailing, 52)
                }
            }
            .task {
                // A sheet dismissed before this ran already called sheetClosed.
                guard !Task.isCancelled else { return }
                pastMeetingsModel.sheetOpened(rows: pastMeetingsRows)
            }
            .onDisappear {
                pastMeetingsModel.sheetClosed()
            }
            .onChange(of: customDictionaryRows) { _, _ in
                pastMeetingsModel.update(rows: pastMeetingsRows)
            }
            .confirmationDialog(
                pastMeetingsFixConfirmationScan.map(DictionaryPastMeetingFixCopy.confirmTitle) ?? "",
                isPresented: Binding(
                    get: { pastMeetingsFixConfirmation != nil },
                    set: { if !$0 { pastMeetingsFixConfirmation = nil } }
                ),
                titleVisibility: .visible,
                presenting: pastMeetingsFixConfirmation
            ) { row in
                if let scan = pastMeetingsModel.scan(for: row) {
                    Button(DictionaryPastMeetingFixCopy.confirmAction(scan)) {
                        trackSettingsAction("fix_past_meetings", page: .general)
                        pastMeetingsModel.fix(row: row)
                    }
                    .keyboardShortcut(.defaultAction)
                }
                Button("Cancel", role: .cancel) {}
            } message: { row in
                if let entry = row.entry, let scan = pastMeetingsModel.scan(for: row) {
                    Text(DictionaryPastMeetingFixCopy.confirmMessage(entry, scan: scan))
                }
            }

            HStack {
                Button {
                    trackSettingsAction("add_correction", page: .general)
                    addCorrectionRow()
                } label: {
                    Label("Add correction", systemImage: "plus")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
                .buttonStyle(SettingsHoverButtonStyle(
                    tone: .accent,
                    normalFill: LibraryTokens.ink.opacity(0.08),
                    normalStroke: LibraryTokens.ink.opacity(0.16)
                ))
                .frame(minHeight: 40)
                .contentShape(RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous))

                Spacer()

                SettingsInlineActionButton(
                    title: "Clear all",
                    tone: .destructive,
                    automationIdentifier: "transcripted.settings.general.corrections.clear-all"
                ) {
                    // One click used to wipe every correction with no undo.
                    showClearCorrectionsConfirm = true
                }
                .disabled(!hasCustomDictionaryContent)
                .help(hasCustomDictionaryContent ? "" : "No saved corrections to clear yet.")
                .alert(clearCorrectionsConfirmTitle, isPresented: $showClearCorrectionsConfirm) {
                    Button("Clear all", role: .destructive) {
                        trackSettingsAction("clear_corrections", page: .general)
                        clearCorrectionRows()
                    }
                    Button("Cancel", role: .cancel) { }
                } message: {
                    Text("This can't be undone.")
                }
            }

            DisclosureGroup("Try a phrase", isExpanded: $showCorrectionPreview) {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Type a sample phrase", text: $customDictionaryPreviewInput)
                        .textFieldStyle(.roundedBorder)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Result")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)

                        Text(customDictionaryPreviewOutput)
                            .font(.body)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(
                                RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous)
                                    .fill(Color(nsColor: .textBackgroundColor).opacity(0.55))
                            )
                    }
                }
                .padding(.top, 8)
            }

            DisclosureGroup("Edit as text", isExpanded: $showAdvancedCorrectionsText) {
                VStack(alignment: .leading, spacing: 8) {
                    TextEditor(text: Binding(
                        get: { customDictionaryText },
                        set: { updateCustomDictionaryText($0) }
                    ))
                    .font(.body.monospaced())
                    .frame(minHeight: 100)
                    .padding(8)
                    .scrollContentBackground(.hidden)
                    .background(
                        RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous)
                            .fill(Color(nsColor: .textBackgroundColor).opacity(0.72))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous)
                            .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                    )

                    Text("Use one per line: wrong -> right.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 4)
        }
    }
}
