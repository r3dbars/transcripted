import Foundation
import SwiftUI

/// Settings › Storage: four rows — the capture folder, how long meeting
/// audio and dictation audio are kept, and Free up space (what the voice
/// models take, with a Review… breakdown and the cleanup). Row explanations
/// live in ⓘ popovers. Local confirmation state lives here; persisted state
/// and filesystem work route through injected callbacks. Support files moved
/// to Advanced (`SupportFilesSettingsRow`).
struct StorageSettingsPage<FailureDetailsButton: View>: View {
    let captureLibraryURL: URL
    let unavailableCaptureLibraryPath: String?
    let captureLibraryMigrationInProgress: Bool
    let captureLibraryMigrationStatus: String?
    let captureLibraryMigrationStatusDetails: String?
    let captureLibraryChoicePromptBinding: Binding<Bool>
    let pendingCaptureLibraryChoice: PendingCaptureLibraryChoice?

    let audioRetentionWindow: AudioRetentionWindow
    let dictationAudioKeepWindow: DictationAudioKeepWindow

    let modelCacheSnapshot: ModelCacheSnapshot?
    let modelCacheLoading: Bool
    let modelCacheCleanupInProgress: Bool
    let modelCacheCleanupStatus: String?
    let modelCacheCleanupStatusDetails: String?
    /// The selected Voice model. Its download stays; another one's can go.
    let effectiveTranscriptionModel: TranscriptionModelChoice
    /// Separate dictation model when migrated Nano opt-in differs from meeting model.
    var separateDictationModel: TranscriptionModelChoice? = nil
    /// Titles and summaries and Smarter cleanup are both off, so the model
    /// they share can go.
    let meetingTitlesModelIsReclaimable: Bool
    /// No agent uses the agent search model, so it can go.
    var agentSearchModelIsReclaimable = true

    let onChooseCaptureLibrary: () -> Void
    let onResetCaptureLibrary: () -> Void
    let onMoveCapturesThenSwitchLibrary: (PendingCaptureLibraryChoice) -> Void
    let onCopyCapturesThenSwitchLibrary: (PendingCaptureLibraryChoice) -> Void
    let onSwitchLibraryWithoutCopying: (PendingCaptureLibraryChoice) -> Void
    let onCancelCaptureLibraryChoice: (PendingCaptureLibraryChoice) -> Void
    let onRemoveReclaimableModelCaches: () -> Void
    let onLoadModelCacheSnapshot: () -> Void
    let onRefreshModelCacheSnapshot: () -> Void
    let onApplyAudioRetentionWindow: (AudioRetentionWindow) -> Void
    let onApplyDictationAudioKeepWindow: (DictationAudioKeepWindow) -> Void
    let failureDetailsButton: (String?) -> FailureDetailsButton

    /// Pending meeting and dictation audio windows, one slot each.
    @AppStorage(AudioStoragePreferences.confirmedFailedWindowKey) private var confirmedFailedWindow = ""
    @State private var retentionPrompts = StorageRetentionPrompts()
    @State private var showReclaimableCacheCleanupConfirmation = false
    @State private var showsModelBreakdown = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsCardLabel(text: "Storage & retention")
            SettingsCard {
                libraryRow
                deleteAudioRow
                if failedMeetingDays != audioRetentionWindow.days {
                    failedMeetingUpgradeRow
                }
                keepDictationAudioRow
                freeUpSpaceRow
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("transcripted.settings.section.storage")

            // Two independent status lines: a lingering migration status must
            // not mask a later cleanup result (or the other way around).
            if let status = captureLibraryMigrationStatus {
                VStack(alignment: .leading, spacing: 4) {
                    if captureLibraryMigrationInProgress {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(status)
                                .font(.caption)
                                .foregroundStyle(LibraryTokens.ink2)
                        }
                    } else {
                        Text(status)
                            .font(LibraryTokens.meta)
                            .foregroundStyle(LibraryTokens.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                        failureDetailsButton(captureLibraryMigrationStatusDetails)
                    }
                }
                .padding(.leading, 4)
            }

            if let status = modelCacheCleanupStatus {
                VStack(alignment: .leading, spacing: 4) {
                    Text(status)
                        .font(LibraryTokens.meta)
                        .foregroundStyle(LibraryTokens.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                    failureDetailsButton(modelCacheCleanupStatusDetails)
                }
                .padding(.leading, 4)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.settings.page.storage")
        .id("transcripted.settings.section.storage")
        .onAppear {
            if modelCacheSnapshot == nil, !modelCacheLoading {
                onLoadModelCacheSnapshot()
            }
        }
        // Switching Voice model changes which downloads can go, and the one
        // just picked may have downloaded since the last measure.
        .onChange(of: effectiveTranscriptionModel) { _, _ in
            if modelCacheSnapshot != nil, !modelCacheLoading {
                onLoadModelCacheSnapshot()
            }
        }
        // One presenter for every Storage prompt. Four stacked alert modifiers
        // shadowed each other, so picking a shorter "Delete meeting audio
        // after" or "Keep dictation audio" window set its pending value, no
        // alert appeared, and the segment snapped back. Routing and copy live
        // in StorageConfirmationPolicy.
        .alert(
            Text(activeConfirmationTitle),
            isPresented: storageConfirmationIsPresented,
            presenting: activeConfirmationSlot
        ) { slot in
            storageConfirmationActions(for: slot)
        } message: { slot in
            storageConfirmationMessage(for: slot)
        }
    }

    private var isUsingDefaultCaptureLibrary: Bool {
        // An unreachable custom folder can still be reset while captures use the fallback.
        let defaultURL = FileManager.default.transcriptedAppSupportRootURL
            .appendingPathComponent("captures", isDirectory: true)
        return unavailableCaptureLibraryPath == nil
            && captureLibraryURL.standardizedFileURL == defaultURL.standardizedFileURL
    }

    private var libraryRow: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsControlRow(
                title: "Folder",
                info: GeneralInfo(
                    title: "Folder",
                    message: "Where meetings and dictations save as Markdown. Any folder works, including a notes vault your agents read."
                ),
                automationIdentifier: "transcripted.settings.storage.capture-library",
                showsDivider: unavailableCaptureLibraryPath == nil
            ) {
                HStack(spacing: 8) {
                    Text((captureLibraryURL.path as NSString).abbreviatingWithTildeInPath)
                        .font(LibraryTokens.meta)
                        .foregroundStyle(LibraryTokens.ink2)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 190, alignment: .trailing)
                        .help(captureLibraryURL.path)

                    SettingsInlineActionButton(title: "Change…", symbolName: "folder") {
                        onChooseCaptureLibrary()
                    }
                    .disabled(captureLibraryMigrationInProgress)

                    SettingsInlineActionButton(title: "Reset") {
                        onResetCaptureLibrary()
                    }
                    .disabled(captureLibraryMigrationInProgress || isUsingDefaultCaptureLibrary)
                }
            }

            if let unavailableCaptureLibraryPath {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "externaldrive.badge.exclamationmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(LibraryTokens.attention)
                        .frame(width: 20)
                    Text("Transcripted can't reach \(unavailableCaptureLibraryPath), so it's saving to the default folder until that one is back or you pick another.")
                        .font(LibraryTokens.meta)
                        .foregroundStyle(LibraryTokens.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .overlay(alignment: .bottom) { SettingsRowHairline() }
            }
        }
    }

    private var failedMeetingDays: Int? {
        audioRetentionWindow.failedMeetingDays(confirmedWindow: confirmedFailedWindow)
    }

    private var failedMeetingInfo: String {
        guard let days = failedMeetingDays else {
            return "Forever keeps failed recordings until you retry or delete them."
        }
        return "At launch, failed recordings older than \(days) days are removed from the retry queue, even without a transcript."
    }

    private var failedMeetingUpgradeRow: some View {
        HStack(spacing: 8) {
            Text("Failed recordings still get 30 days so you have time to retry them.")
                .font(LibraryTokens.meta)
                .foregroundStyle(LibraryTokens.ink2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("Use 7 days…") {
                retentionPrompts.requestShortFailedWindow(audioRetentionWindow)
            }
            .buttonStyle(.transcriptedQuiet)
            .accessibilityIdentifier("transcripted.settings.storage.failed-meeting-retention")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) { SettingsRowHairline() }
    }

    private var deleteAudioRow: some View {
        SettingsControlRow(
            title: "Keep meeting audio",
            info: GeneralInfo(
                title: "Keep meeting audio",
                message: "Transcripts stay. Starred meetings keep their audio. Don't keep removes other recordings once the speakers are named or after 7 days. \(failedMeetingInfo)"
            ),
            automationIdentifier: "transcripted.settings.storage.delete-audio"
        ) {
            Picker("Keep meeting audio", selection: audioRetentionWindowBinding) {
                ForEach(AudioRetentionWindow.allCases) { window in
                    Text(Self.keepTitle(for: window)).tag(window)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
        }
    }

    /// The stored meeting window says when audio is deleted ("Never"); the
    /// row asks how long it's kept, so `.never` reads "Forever".
    static func keepTitle(for window: AudioRetentionWindow) -> String {
        window == .never ? "Forever" : window.title
    }

    private var keepDictationAudioRow: some View {
        SettingsControlRow(
            title: "Keep dictation audio",
            info: GeneralInfo(
                title: "Keep dictation audio",
                message: "Lets you play back and transcribe dictations again. Text is always kept."
            ),
            automationIdentifier: "transcripted.settings.storage.keep-dictation-audio"
        ) {
            Picker("Keep dictation audio", selection: dictationAudioKeepWindowBinding) {
                ForEach(DictationAudioKeepWindow.allCases) { window in
                    Text(window.title).tag(window)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
        }
    }

    /// Model-cache inspection and cleanup (a protected surface): the row says
    /// what can go, Review… shows what each voice model store takes and holds
    /// the cleanup.
    private var freeUpSpaceRow: some View {
        SettingsControlRow(
            title: "Free up space",
            info: GeneralInfo(
                title: "Free up space",
                message: "Removes old voice model files Transcripted no longer needs. The ones you use stay."
            ),
            automationIdentifier: "transcripted.settings.storage.free-up-space",
            showsDivider: false
        ) {
            HStack(spacing: 8) {
                if modelCacheLoading, modelCacheSnapshot == nil {
                    ProgressView().controlSize(.small)
                } else if let snapshot = modelCacheSnapshot {
                    let reclaimableBytes = cleanupBytes(in: snapshot)
                    // Both cleanups close the Review… panel first, so the
                    // row itself says a removal is running.
                    if modelCacheCleanupInProgress {
                        ProgressView().controlSize(.small)
                        Text("Removing…")
                            .font(LibraryTokens.meta)
                            .foregroundStyle(LibraryTokens.ink2)
                    } else {
                        Text(reclaimableBytes > 0
                            ? "\(ModelCacheInventory.formattedByteCount(reclaimableBytes)) can go"
                            : "Nothing to clean up")
                            .font(LibraryTokens.metaNumeric)
                            .foregroundStyle(LibraryTokens.ink2)
                    }

                    SettingsInlineActionButton(
                        title: "Review…",
                        automationIdentifier: "transcripted.settings.storage.free-up-space.review"
                    ) {
                        showsModelBreakdown = true
                    }
                    .popover(isPresented: $showsModelBreakdown, arrowEdge: .bottom) {
                        modelBreakdown(snapshot)
                    }
                } else {
                    SettingsInlineActionButton(title: "Scan") {
                        onRefreshModelCacheSnapshot()
                    }
                }
            }
        }
    }

    private var includeWhisperInCleanup: Bool {
        !effectiveTranscriptionModel.isWhisper && !(separateDictationModel?.isWhisper ?? false)
    }

    /// Active Cohere variants (meeting and/or migrated dictation model); others can go.
    private var selectedCohereVariants: Set<CohereModelVariant> {
        Set([effectiveTranscriptionModel.cohereVariant, separateDictationModel?.cohereVariant].compactMap { $0 })
    }

    private var tinyInUse: Bool {
        effectiveTranscriptionModel == .tinyASR || separateDictationModel == .tinyASR
    }

    private func cleanupBytes(in snapshot: ModelCacheSnapshot) -> Int64 {
        snapshot.reclaimableBytes(
            includeWhisper: includeWhisperInCleanup,
            includeMeetingTitles: meetingTitlesModelIsReclaimable,
            includeAgentSearch: agentSearchModelIsReclaimable,
            includeCohere: snapshot.reclaimableCohereVariants(selected: selectedCohereVariants),
            includeTinyASR: !tinyInUse
        )
    }

    /// What each store takes, then the cleanup. Sizes only; nothing here
    /// opens a file.
    private func modelBreakdown(_ snapshot: ModelCacheSnapshot) -> some View {
        let reclaimableBytes = cleanupBytes(in: snapshot)
        return VStack(alignment: .leading, spacing: 10) {
            Text("Voice models on this Mac")
                .textRole(.heading)

            VStack(alignment: .leading, spacing: 6) {
                let staleBytes = snapshot.staleFluidAudioModelBytes
                    + (includeWhisperInCleanup ? 0 : snapshot.staleWhisperModelBytes)
                let whisperDisplayBytes = includeWhisperInCleanup
                    ? snapshot.whisperModelsBytes
                    : max(0, snapshot.whisperModelsBytes - snapshot.staleWhisperModelBytes)
                breakdownLine("Speech models", snapshot.formattedFluidAudioModelsSize)
                breakdownLine("Old models", staleBytes > 0
                    ? "\(ModelCacheInventory.formattedByteCount(staleBytes)), can go"
                    : "None")
                breakdownLine("Whisper", whisperDisplayBytes > 0
                    ? (includeWhisperInCleanup
                        ? "\(ModelCacheInventory.formattedByteCount(whisperDisplayBytes)), can go"
                        : "\(ModelCacheInventory.formattedByteCount(whisperDisplayBytes)), in use")
                    : "None")
                if snapshot.tinyASRBytes > 0 {
                    let size = ModelCacheInventory.formattedByteCount(snapshot.tinyASRBytes)
                    breakdownLine("TinyASR", size + (tinyInUse ? ", in use" : ", can go"))
                }
                ForEach(CohereModelVariant.allCases) { variant in
                    if let line = snapshot.cohereStorageLine(for: variant, selected: selectedCohereVariants) {
                        breakdownLine(variant.modelChoice.title, line)
                    }
                }
                // Without the Whisper bytes listed above (Cohere is already
                // left out of the app cache).
                breakdownLine("App cache", snapshot.formattedAppCacheOnlySize)
                breakdownLine("Meeting titles", snapshot.meetingTitlesModelBytes > 0
                    ? (meetingTitlesModelIsReclaimable
                        ? "\(snapshot.formattedMeetingTitlesModelSize), can go"
                        : "\(snapshot.formattedMeetingTitlesModelSize), in use")
                    : "None")
                if snapshot.writingModelBytes > 0 {
                    breakdownLine("Old writing models", "\(snapshot.formattedWritingModelSize), can go")
                }
                agentSearchLine(snapshot)
            }

            HStack(spacing: 8) {
                if reclaimableBytes > 0 {
                    SettingsInlineActionButton(
                        title: modelCacheCleanupInProgress ? "Removing…" : "Free up space",
                        tone: .destructive
                    ) {
                        // Raise the confirm once the popover is gone: a
                        // dialog presented while a popover is closing can be
                        // dropped, leaving the button looking dead.
                        showsModelBreakdown = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            showReclaimableCacheCleanupConfirmation = true
                        }
                    }
                    .disabled(modelCacheCleanupInProgress || modelCacheLoading)
                }

                SettingsInlineActionButton(title: "Rescan", symbolName: "arrow.clockwise") {
                    onRefreshModelCacheSnapshot()
                }
                .disabled(modelCacheLoading)
                .help("Rescan model storage sizes.")
            }
        }
        .padding(16)
        .frame(width: 300, alignment: .leading)
    }

    /// Same shape as Meeting titles: its size, then in use or can go. No
    /// Remove of its own, since a model in use downloads again by itself.
    @ViewBuilder
    private func agentSearchLine(_ snapshot: ModelCacheSnapshot) -> some View {
        if let value = AgentSearchSettingsCopy.storageLine(
            bytes: snapshot.agentSearchModelBytes,
            isReclaimable: agentSearchModelIsReclaimable
        ) {
            breakdownLine(AgentSearchSettingsCopy.storageTitle, value)
        }
    }

    private func breakdownLine(_ title: String, _ value: String) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(LibraryTokens.body)
                .foregroundStyle(LibraryTokens.ink)
            Spacer(minLength: 12)
            Text(value)
                .font(LibraryTokens.meta)
                .monospacedDigit()
                .foregroundStyle(LibraryTokens.ink2)
        }
    }

    private var audioRetentionWindowBinding: Binding<AudioRetentionWindow> {
        Binding(
            get: { audioRetentionWindow },
            set: { window in
                performRetention(retentionPrompts.pickMeeting(window, current: audioRetentionWindow))
            }
        )
    }
}

private extension StorageSettingsPage {
    /// A shorter window (or Don't keep) can delete audio already kept, so it
    /// asks first, like the meeting row.
    var dictationAudioKeepWindowBinding: Binding<DictationAudioKeepWindow> {
        Binding(
            get: { dictationAudioKeepWindow },
            set: { window in
                performRetention(retentionPrompts.pickDictation(window, current: dictationAudioKeepWindow))
            }
        )
    }

    /// Routes an audio-window change to its own setting's callback only.
    func performRetention(_ effect: StorageRetentionEffect) {
        effect.perform(
            applyMeeting: onApplyAudioRetentionWindow,
            applyDictation: onApplyDictationAudioKeepWindow
        )
    }
}

private extension StorageSettingsPage {
    var confirmationStates: StorageConfirmationStates {
        retentionPrompts.states(
            hasCaptureLibraryChoice: captureLibraryChoicePromptBinding.wrappedValue
                && pendingCaptureLibraryChoice != nil,
            wantsFreeUpSpace: showReclaimableCacheCleanupConfirmation
        )
    }

    var activeConfirmationSlot: StorageConfirmationSlot? {
        StorageConfirmationPolicy.activeSlot(confirmationStates)
    }

    var activeConfirmationTitle: String {
        activeConfirmationSlot.map {
            StorageConfirmationPolicy.title(for: $0, states: confirmationStates)
        } ?? ""
    }

    /// Dismissal clears only the prompt that was showing, so a second pending
    /// prompt (rare) presents next instead of being wiped.
    var storageConfirmationIsPresented: Binding<Bool> {
        Binding(
            get: { activeConfirmationSlot != nil },
            set: { isPresented in
                guard !isPresented, let slot = activeConfirmationSlot else { return }
                switch slot {
                case .captureLibrary:
                    captureLibraryChoicePromptBinding.wrappedValue = false
                case .meetingAudio, .failedMeetingAudio, .dictationAudio:
                    retentionPrompts.dismiss(slot)
                case .freeUpSpace:
                    showReclaimableCacheCleanupConfirmation = false
                }
            }
        )
    }

    @ViewBuilder
    func storageConfirmationActions(for slot: StorageConfirmationSlot) -> some View {
        switch slot {
        case .captureLibrary:
            if let choice = pendingCaptureLibraryChoice {
                Button(choice.moveButtonTitle) {
                    onMoveCapturesThenSwitchLibrary(choice)
                }
                .keyboardShortcut(.defaultAction)
                Button("Copy instead") {
                    onCopyCapturesThenSwitchLibrary(choice)
                }
                Button("Just switch") {
                    onSwitchLibraryWithoutCopying(choice)
                }
            }
            // Captured with the alert, so Cancel still knows the choice
            // whether SwiftUI clears the pending choice before or after it runs.
            let cancelledChoice = pendingCaptureLibraryChoice
            Button("Cancel", role: .cancel) {
                if let cancelledChoice {
                    onCancelCaptureLibraryChoice(cancelledChoice)
                }
            }
        case .meetingAudio:
            // Built with the alert, so it holds this prompt's window whether
            // SwiftUI runs the action before or after dismissal clears it.
            let effect = retentionPrompts.confirmEffect(for: .meetingAudio)
            if effect != .none {
                Button("Delete old audio", role: .destructive) {
                    performRetention(effect)
                }
            }
            // Return lands on the safe choice, as before.
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        case .failedMeetingAudio:
            if let window = retentionPrompts.pendingFailedWindow {
                Button("Use 7 days", role: .destructive) {
                    AudioStoragePreferences.confirmFailedWindow(window)
                }
            }
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        case .dictationAudio:
            let effect = retentionPrompts.confirmEffect(for: .dictationAudio)
            if effect != .none {
                Button("Delete audio", role: .destructive) {
                    performRetention(effect)
                }
            }
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        case .freeUpSpace:
            Button("Remove", role: .destructive) {
                onRemoveReclaimableModelCaches()
            }
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        }
    }

    @ViewBuilder
    func storageConfirmationMessage(for slot: StorageConfirmationSlot) -> some View {
        switch slot {
        case .captureLibrary:
            Text(pendingCaptureLibraryChoice?.promptMessage ?? "")
        case .meetingAudio:
            Text(retentionPrompts.pendingMeeting.map(StorageConfirmationPolicy.meetingAudioMessage(for:)) ?? "")
        case .failedMeetingAudio:
            Text(StorageConfirmationPolicy.failedMeetingWarning)
        case .dictationAudio:
            Text(retentionPrompts.pendingDictation.map(StorageConfirmationPolicy.dictationAudioMessage(for:)) ?? "")
        case .freeUpSpace:
            Text(StorageConfirmationPolicy.freeUpSpaceMessage(
                whisperIsSelected: !includeWhisperInCleanup,
                removesMeetingTitlesModel: meetingTitlesModelIsReclaimable
                    && (modelCacheSnapshot?.meetingTitlesModelBytes ?? 0) > 0,
                removesWritingModels: (modelCacheSnapshot?.writingModelBytes ?? 0) > 0,
                removesAgentSearchModel: agentSearchModelIsReclaimable
                    && (modelCacheSnapshot?.agentSearchModelBytes ?? 0) > 0,
                removedCohereModelTitles: (modelCacheSnapshot?.reclaimableCohereVariants(selected: selectedCohereVariants) ?? [])
                    .map(\.modelChoice.title) + (!tinyInUse && (modelCacheSnapshot?.tinyASRBytes ?? 0) > 0 ? ["TinyASR"] : [])
            ))
        }
    }
}

struct PendingCaptureLibraryChoice: Equatable {
    let currentLibrary: URL
    let newLibrary: URL
    let preferenceURL: URL?
    let destinationKind: CaptureLibraryDestinationKind
    /// Folders preparing `newLibrary` created; Cancel removes the ones still empty.
    var createdFolders: [URL] = []

    var moveButtonTitle: String {
        switch destinationKind {
        case .custom:
            return "Move to new folder"
        case .defaultLibrary:
            return "Move to default folder"
        }
    }

    var promptMessage: String {
        "Your current library has saved meetings, dictations, or writing. Move puts them in the \(destinationDescription) and sends the old copies to the Trash. Copy instead keeps them in both places, which uses twice the space. Just switch leaves everything in \(currentLibrary.path), and Transcripted and connected agents will only see the \(destinationDescription)."
    }

    var destinationDescription: String {
        switch destinationKind {
        case .custom:
            return "new folder"
        case .defaultLibrary:
            return "default folder"
        }
    }
}

enum CaptureLibraryDestinationKind: Equatable {
    case custom
    case defaultLibrary
}
