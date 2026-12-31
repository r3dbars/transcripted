// STTRouter.swift
// Shared STT router for dictation, meetings, and imported audio.

import Combine
import FluidAudio
import Foundation
import TranscriptedCore

@MainActor
class STTRouter: ObservableObject {
    /// Dictation waveform live meter (kept off `objectWillChange`; see `DictationAudioLevels`).
    let audioLevels: DictationAudioLevels
    let parakeetEngine: ParakeetEngine
    private let whisperEngine = WhisperEngine()
    let tinyASR = TinyASRModel()
    let cohereNano = CohereNanoModel()

    /// Dictation selection (only migrated Nano opt-ins differ from `selectedMeetingModel`).
    @Published private(set) var selectedModel: TranscriptionModelChoice
    @Published private(set) var selectedMeetingModel: TranscriptionModelChoice
    @Published private(set) var modelDownloadState: ParakeetModelState = .notLoaded
    @Published private(set) var separateMeetingModelState: ParakeetModelState?
    @Published var isRecording = false
    /// True while a take finishes or Transcribe again runs over a saved dictation.
    @Published var isTranscribing = false
    /// Transcribe again is running (`transcribeSavedDictation`).
    @Published private(set) var isTranscribingSavedDictation = false
    @Published var recordingInterrupted = false
    @Published var isRecovering = false
    @Published var inputFormatReady = true
    private(set) var lastEmptyTranscriptionReason: DictationEmptyTranscriptionReason?
    /// What the last take's second try did; nil when the first returned words.
    private(set) var lastEmptyRetryOutcome: DictationEmptyInferencePolicy.RetryOutcome?
    /// Held-back `.otherLanguage` dictation text for Paste Anyway (memory only).
    private(set) var heldBackDictationText: String?

    private var cancellables: Set<AnyCancellable> = []
    private var recordingModelOwnership = TranscriptionRecordingModelOwnership()
    private(set) var warmupOwnership = TranscriptionModelWarmupOwnership()
    private var backgroundWarmupTask: Task<Void, Never>?
    private var backgroundWarmupGeneration = SupersessionEpoch()
    private var isShuttingDown = false

    private var activeRecordingModel: TranscriptionModelChoice? {
        recordingModelOwnership.activeLease?.model
    }

    var tinyASRRecordingHint: String? {
        // A nil hint on an active lease means Auto-detect for that entire take.
        if let lease = recordingModelLease { return lease.tinyASRHint }
        return TranscriptionLanguagePreferences.tinyASRHint()
    }

    var recordingModelLease: TranscriptionRecordingModelLease? {
        recordingModelOwnership.activeLease
    }

    var recordingModel: TranscriptionModelChoice {
        activeRecordingModel
            ?? warmupOwnership.foregroundModel(on: selectedModel.runtime)
            ?? selectedModel
    }

    var isModelLoaded: Bool {
        isModelLoaded(for: selectedModel)
    }

    var isRecordingModelLoaded: Bool {
        isModelLoaded(for: recordingModel)
    }

    var recordingModelDownloadState: ParakeetModelState {
        modelDownloadState(for: recordingModel)
    }


    var inputDeviceName: String { parakeetEngine.inputDeviceName }
    var lastRecordingWasDigitalSilence: Bool { parakeetEngine.lastRecordingWasDigitalSilence }
    var isRecordingFromSharedMeetingMic: Bool { parakeetEngine.isRecordingFromSharedMeetingMic }
    var hasRecoverableRecording: Bool { parakeetEngine.hasRecoverableRecording }

    /// One take, kept across a device-recovery restart within it.
    var dictationRecordingIdentity: UUID { parakeetEngine.recordingIdentity }

    /// Sends a copy of this dictation's mic audio to the island's live
    /// preview, or stops (nil). Every model records through the same engine.
    func setDictationPreviewSink(_ sink: DictationPreviewSampleSink?) {
        parakeetEngine.pendingSamplesLock.withLock { parakeetEngine.previewSink = sink }
    }
    var dictationAudioRouteAnalyticsContext: [String: String] {
        parakeetEngine.currentAudioRouteAnalyticsContext
    }

    init() {
        // Carry over the dictation-only opt-in before reading the selections.
        TranscriptionModelPreferences.migrateLegacyCohereNanoSwitch(
            cohereNanoIsDownloaded: { CohereNanoEngine.shared.isDownloaded(.nano) }
        )
        let models = TranscriptionModelPreferences.preferredModels()
        selectedModel = models.dictation
        selectedMeetingModel = models.meeting
        let audioLevels = DictationAudioLevels()
        self.audioLevels = audioLevels
        parakeetEngine = ParakeetEngine(audioLevels: audioLevels)
        parakeetEngine.$isRecording.assign(to: &$isRecording)
        parakeetEngine.$isTranscribing
            .combineLatest($isTranscribingSavedDictation)
            .map { $0 || $1 }
            .removeDuplicates()
            .assign(to: &$isTranscribing)
        parakeetEngine.$recordingInterrupted.assign(to: &$recordingInterrupted)
        parakeetEngine.$isRecovering.assign(to: &$isRecovering)
        parakeetEngine.$inputFormatReady.assign(to: &$inputFormatReady)

        parakeetEngine.$modelDownloadState
            .sink { [weak self] state in
                guard let self else { return }
                // @Published emits before storage changes. Forward the emitted
                // value with its concrete model so it updates the right selection.
                let model: TranscriptionModelChoice = self.parakeetEngine.modelVariant == .v3
                    ? .parakeetTDTv3 : .parakeetUltraExperimental
                self.refreshModelDownloadState(publishedModel: model, publishedState: state)
            }
            .store(in: &cancellables)

        whisperEngine.$modelDownloadState
            .sink { [weak self] state in
                guard let self else { return }
                let model = TranscriptionModelChoice.whisperLargeV3Turbo
                self.refreshModelDownloadState(
                    publishedModel: model,
                    publishedState: self.whisperEngine.modelDownloadState(for: model, publishedState: state)
                )
            }
            .store(in: &cancellables)

        tinyASR.$state.sink { [weak self] state in
            self?.refreshModelDownloadState(publishedModel: .tinyASR, publishedState: state)
        }.store(in: &cancellables)

        cohereNano.$modelDownloadState
            .sink { [weak self] state in
                guard let self else { return }
                let owner = self.cohereNano.stateOwner
                let publishedModel = owner?.modelChoice
                let publishedState = owner.map {
                    self.cohereNano.modelDownloadState(for: $0, emittedState: state)
                }
                self.refreshModelDownloadState(publishedModel: publishedModel, publishedState: publishedState)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .transcriptionModelPreferenceDidChange)
            .sink { [weak self] _ in
                self?.handleModelSelectionChange()
            }
            .store(in: &cancellables)

        refreshModelDownloadState()
    }

    func isModelLoaded(for model: TranscriptionModelChoice) -> Bool {
        switch model {
        case .parakeetTDTv3:
            return parakeetEngine.isModelLoaded(for: .v3)
        case .parakeetUltraExperimental:
            return parakeetEngine.isModelLoaded(for: .ultra)
        case .whisperLargeV3Turbo:
            return whisperEngine.isModelLoaded(for: model)
        case .tinyASR: return tinyASR.engine != nil
        case .cohereNano:
            return cohereNano.isReady(for: .nano)
        case .cohereTranscribe2B:
            return cohereNano.isReady(for: .transcribe2B)
        }
    }

    private func handleModelSelectionChange() {
        let next = TranscriptionModelPreferences.preferredModels()
        guard next.dictation != selectedModel || next.meeting != selectedMeetingModel else { return }
        let previousModels = Set([selectedModel, selectedMeetingModel])
        cohereNano.noteSelection(of: next.dictation)
        if next.meeting != next.dictation { cohereNano.noteSelection(of: next.meeting) }

        for model in previousModels where model != next.dictation && model != next.meeting {
            let hadBackgroundWarmup = warmupOwnership.takeBackgroundWarmup(whenSwitchingFrom: model) != nil
            if hadBackgroundWarmup || !warmupOwnership.hasForegroundUse(on: model.runtime) {
                cancelAndTeardownModel(model)
            }
        }
        if selectedModel != next.dictation { selectedModel = next.dictation }
        if selectedMeetingModel != next.meeting { selectedMeetingModel = next.meeting }
        refreshModelDownloadState()
        scheduleSelectedModelWarmup()
    }

    private func cancelAndTeardownModel(_ model: TranscriptionModelChoice) {
        switch model {
        case .parakeetTDTv3, .parakeetUltraExperimental:
            parakeetEngine.cancelModelWork()
            parakeetEngine.teardownModel()
        case .whisperLargeV3Turbo:
            whisperEngine.cleanup()
        case .tinyASR: tinyASR.release()
        case .cohereNano:
            cohereNano.release(variant: .nano)
        case .cohereTranscribe2B:
            cohereNano.release(variant: .transcribe2B)
        }
    }

    func initializeRecordingModel() async {
        await initialize(model: recordingModel)
    }

    func initializeSelectedModelInBackground() async {
        guard !isShuttingDown, !Task.isCancelled else { return }
        let model = selectedModel
        guard !isModelLoaded(for: model) else {
            refreshModelDownloadState()
            return
        }

        // Joining the same model is safe. A different model sharing the runtime
        // (Parakeet or Whisper variants) must wait until active foreground use ends.
        if warmupOwnership.hasForegroundUse(on: model.runtime) {
            if warmupOwnership.hasForegroundUse(of: model) {
                await initializeModel(model)
            }
            return
        }

        guard let lease = warmupOwnership.beginBackgroundWarmup(for: model) else { return }
        await initializeModel(model)
        warmupOwnership.finishBackgroundWarmup(
            lease,
            modelIsLoaded: isModelLoaded(for: model)
        )
    }

    func prefetchSelectedModelFilesForExistingInstall() async {
        guard let variant = selectedModel.parakeetVariant else { return }
        guard !warmupOwnership.hasForegroundUse(on: .parakeet) else { return }
        await parakeetEngine.prefetchModelFilesIfNeeded(variant: variant)
        refreshModelDownloadState()
    }

    @discardableResult
    func initialize(model: TranscriptionModelChoice) async -> TranscriptionModelChoice {
        guard !isShuttingDown else { return model }
        let resolvedModel = beginForegroundUse(of: model)
        defer { endForegroundUse(of: resolvedModel) }
        await initializeModel(resolvedModel)
        return resolvedModel
    }

    func initializeRetainedModel(_ model: TranscriptionModelChoice) async {
        guard !isShuttingDown else { return }
        await initializeModel(model)
    }

    @discardableResult
    func retainModelForForegroundUse(
        _ model: TranscriptionModelChoice
    ) -> TranscriptionModelChoice {
        beginForegroundUse(of: model)
    }

    func releaseModelFromForegroundUse(_ model: TranscriptionModelChoice) {
        endForegroundUse(of: model)
    }

    private func beginForegroundUse(
        of model: TranscriptionModelChoice
    ) -> TranscriptionModelChoice {
        let claim = warmupOwnership.claimForegroundUse(of: model)
        cohereNano.noteSelection(of: claim.model)
        if let obsoleteModel = claim.obsoleteBackgroundModel {
            cancelAndTeardownModel(obsoleteModel)
        }
        return claim.model
    }

    private func endForegroundUse(of model: TranscriptionModelChoice) {
        guard warmupOwnership.releaseForegroundUse(of: model) else { return }

        if model != selectedModel && model != selectedMeetingModel {
            cancelAndTeardownModel(model)
        }
        if !isModelLoaded(for: selectedModel) {
            scheduleSelectedModelWarmup()
        }
    }

    private func setActiveRecordingModel(_ model: TranscriptionModelChoice) {
        let resolvedModel = beginForegroundUse(of: model)
        if let variant = resolvedModel.parakeetVariant {
            // Cached-model fast start may beat its async warmup task. Select
            // the leased variant before isRecording protects that identity.
            parakeetEngine.prepareModelVariantForRecording(variant)
        }
        let replacement = recordingModelOwnership.replace(
            with: resolvedModel,
            tinyASRHint: resolvedModel == .tinyASR ? TranscriptionLanguagePreferences.tinyASRHint() : nil
        )
        if let replacedModel = replacement.replacedModel {
            endForegroundUse(of: replacedModel)
        }
    }

    private func clearActiveRecordingModel(
        ifMatching lease: TranscriptionRecordingModelLease? = nil
    ) {
        let model: TranscriptionModelChoice?
        if let lease {
            model = recordingModelOwnership.release(ifMatching: lease)
        } else {
            model = recordingModelOwnership.takeActiveModel()
        }
        guard let model else { return }
        endForegroundUse(of: model)
    }

    private func scheduleSelectedModelWarmup() {
        guard !isShuttingDown else { return }
        let generation = backgroundWarmupGeneration.begin()
        backgroundWarmupTask?.cancel()
        backgroundWarmupTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, !self.isShuttingDown else { return }
            await self.initializeSelectedModelInBackground()
            guard self.backgroundWarmupGeneration.finishIfCurrent(generation) else { return }
            self.backgroundWarmupTask = nil
        }
    }

    private func initializeModel(_ model: TranscriptionModelChoice) async {
        guard !isModelLoaded(for: model) else {
            refreshModelDownloadState()
            return
        }

        switch model {
        case .parakeetTDTv3:
            await parakeetEngine.initialize(variant: .v3)
        case .parakeetUltraExperimental:
            await parakeetEngine.initialize(variant: .ultra)
        case .whisperLargeV3Turbo:
            await whisperEngine.initialize(model: model)
        case .tinyASR: await tinyASR.initialize()
        case .cohereNano:
            await cohereNano.initialize(variant: .nano)
        case .cohereTranscribe2B:
            await cohereNano.initialize(variant: .transcribe2B)
        }
        refreshModelDownloadState()
    }

    /// Starts the shared load without tying a UI waiter's deadline to its lifetime.
    func requestRecordingModelInitialization() {
        let model = recordingModel
        Task { @MainActor [weak self] in
            await self?.initialize(model: model)
        }
    }

    /// Wait for a state transition, cancellation, or deadline.
    func waitForRecordingModelLoadProgress(until deadline: TimeInterval) async {
        guard !isRecordingModelLoaded, !Task.isCancelled,
              ProcessInfo.processInfo.systemUptime < deadline else { return }
        let changes: AnyPublisher<Void, Never>
        switch recordingModel.runtime {
        case .parakeet:
            changes = parakeetEngine.$modelDownloadState.dropFirst().map { _ in () }.eraseToAnyPublisher()
        case .whisper:
            changes = whisperEngine.$modelDownloadState.dropFirst().map { _ in () }.eraseToAnyPublisher()
        case .tinyASR: changes = tinyASR.$state.dropFirst().map { _ in () }.eraseToAnyPublisher()
        case .cohere:
            changes = cohereNano.$modelDownloadState.dropFirst().map { _ in () }.eraseToAnyPublisher()
        }
        await ModelLoadProgressWaiter.wait(for: changes, until: deadline)
        refreshModelDownloadState()
    }

    func startRecording() async -> Bool {
        setActiveRecordingModel(selectedModel)
        // A take that never reached transcription must not be scored as this one.
        parakeetEngine.pendingPinnedSpeedPathTake = nil
        return await parakeetEngine.startRecording()
    }

    func startRecordingRecoveryAttempt() async -> Bool {
        setActiveRecordingModel(selectedModel)
        return await parakeetEngine.startRecording(isRecoveryAttempt: true)
    }

    func startRecordingFromSharedMeetingMic(claim: SharedMeetingMicClaim) -> Bool {
        setActiveRecordingModel(selectedModel)
        parakeetEngine.pendingPinnedSpeedPathTake = nil
        return parakeetEngine.startSharedMeetingMicRecording(claim: claim)
    }

    func resumeRegularRecordingAfterSharedMeetingMicEndedIfNeeded() async {
        await parakeetEngine.resumeRegularRecordingAfterSharedMeetingMicEndedIfNeeded()
    }

    var isAwaitingInputReadinessAfterWake: Bool {
        parakeetEngine.recoveryState.isAwaitingInputReadinessAfterWake
    }

    func waitForWakeInputReadiness(until deadline: TimeInterval) async {
        // Combine the current values too. Readiness may have changed before the
        // waiter subscribed, and the start loop rechecks it after resuming.
        let changes = DictationReadinessWaitPolicy.readyInputChanges(
            isRecovering: $isRecovering.eraseToAnyPublisher(),
            inputFormatReady: $inputFormatReady.eraseToAnyPublisher()
        )
        await ModelLoadProgressWaiter.wait(for: changes, until: deadline)
    }

    func refreshInputReadiness() async {
        await parakeetEngine.prewarm()
    }

    func forceInputReadinessRecovery(reason: String) async {
        await parakeetEngine.forceInputReadinessRecovery(reason: reason)
    }

    func stopRecording() async {
        await parakeetEngine.stopRecording()
    }

    func snapshotRecordedSamplesForPersistence() async -> RecordedSpeechSamples? {
        await parakeetEngine.snapshotRecordedSamplesForPersistence()
    }

    func resetAfterFailedRecordingStart() async {
        clearActiveRecordingModel()
        await parakeetEngine.resetAfterFailedRecordingStart()
    }

    func abandonBlockedRecordingStart(reason: String) {
        clearActiveRecordingModel()
        parakeetEngine.abandonBlockedRecordingStart(reason: reason)
    }

    func transcribe(preparedRecording: RecordedSpeechSamples? = nil) async -> String? {
        let model = recordingModelOwnership.activeLease?.model ?? selectedModel
        heldBackDictationText = nil
        let text = await transcribeWithRecordingModel(preparedRecording: preparedRecording)
        // Words (even held back ones) or an empty take score the pinned
        // recorder's speed-only use of this mic.
        defer {
            parakeetEngine.scorePendingPinnedSpeedPathTake(text: text, emptyReason: lastEmptyTranscriptionReason)
        }
        // The policy reads the person's languages (a Carbon keyboard lookup)
        // only when the text is nearly all one non-Latin script.
        guard let text, !Task.isCancelled,
              let script = DictationLanguageScriptPolicy.unexpectedScript(
                  in: text,
                  userLanguageCodes: { DictationUserLanguages.current() }
              ) else { return text }
        // A multilingual model probably guessed a language this person doesn't
        // use (Russian for an English speaker). Don't paste it unasked; the
        // message offers Paste Anyway in case the text is right.
        heldBackDictationText = text
        lastEmptyTranscriptionReason = .otherLanguage
        EventReporter.shared.capture(
            level: .warning,
            engine: "dictation",
            event: "dictation_output_language_mismatch",
            message: "Dictation text was in a writing system none of the Mac's languages use",
            context: ["model": model.rawValue, "script": script.rawValue]
        )
        return nil
    }

    private func transcribeWithRecordingModel(preparedRecording: RecordedSpeechSamples?) async -> String? {
        let recordingLease = recordingModelOwnership.activeLease
        let model = recordingLease?.model ?? selectedModel
        lastEmptyTranscriptionReason = nil
        lastEmptyRetryOutcome = nil
        defer {
            if let recordingLease {
                clearActiveRecordingModel(ifMatching: recordingLease)
            }
        }

        switch model {
        case .parakeetTDTv3, .parakeetUltraExperimental:
            guard isModelLoaded(for: model) else {
                lastEmptyTranscriptionReason = .modelFailure
                EventReporter.shared.capture(
                    level: .error,
                    engine: "parakeet",
                    event: "asr_manager_unavailable",
                    message: "Requested Parakeet model is not available for transcription",
                    context: dictationAudioRouteAnalyticsContext.merging(["model": model.rawValue]) { _, new in new }
                )
                return nil
            }
            let text = await parakeetEngine.transcribe(preparedRecording: preparedRecording)
            if !Task.isCancelled {
                lastEmptyTranscriptionReason = text == nil ? parakeetEngine.lastEmptyTranscriptionReason : nil
                lastEmptyRetryOutcome = parakeetEngine.lastEmptyRetryOutcome
            }
            return text
        case .whisperLargeV3Turbo:
            return await transcribeUsingExternalEngine(
                model: model,
                preparedRecording: preparedRecording
            ) { [self] samples in
                try await whisperEngine.transcribeSamples(
                    samples,
                    source: .microphone,
                    model: model
                )
            }
        case .tinyASR:
            let hint = tinyASRRecordingHint
            return await transcribeUsingExternalEngine(model: model, preparedRecording: preparedRecording) { [self] samples in
                try await tinyASR.transcribe(samples, language: hint)
            }
        case .cohereNano, .cohereTranscribe2B:
            guard let variant = model.cohereVariant else { return nil }
            return await transcribeUsingExternalEngine(
                model: model,
                preparedRecording: preparedRecording
            ) { [self] samples in
                try await transcribeDictationWithCohere(samples, variant: variant)
            }
        }
    }

    /// Shared drain/transcribe/report flow for non-Parakeet dictation engines.
    private func transcribeUsingExternalEngine(
        model: TranscriptionModelChoice,
        preparedRecording: RecordedSpeechSamples?,
        transcribe: ([Float]) async throws -> String
    ) async -> String? {
        let engineName = model.engineName
        let context = dictationAudioRouteAnalyticsContext.merging(["model": model.rawValue]) { _, new in new }
        await initialize(model: model)
        guard !Task.isCancelled else { return nil }
        guard isModelLoaded(for: model) else {
            lastEmptyTranscriptionReason = .modelFailure
            EventReporter.shared.capture(
                level: .error,
                engine: engineName,
                event: "dictation_model_unavailable",
                message: "\(model.title) was selected but is not loaded",
                context: context
            )
            return nil
        }

        guard let recording = await parakeetEngine.drainRecordedSamplesForExternalTranscription(
            engineName: engineName,
            preparedRecording: preparedRecording
        ) else {
            if !Task.isCancelled { lastEmptyTranscriptionReason = parakeetEngine.lastEmptyTranscriptionReason }
            return nil
        }

        guard let transcriptionOwner = parakeetEngine.currentRecordedTranscriptionLease else { return nil }
        let consumedRevision = parakeetEngine.currentRecordedSamplesRevision
        var retryOutcome: DictationEmptyInferencePolicy.RetryOutcome?
        return await ExternalEngineTranscription.run(
            lease: transcriptionOwner,
            release: { lease in
                parakeetEngine.finishExternalTranscription(
                    ownedBy: lease,
                    expectedRevision: consumedRevision
                )
            },
            model: {
                let attempt = try await DictationEmptyRetry.run(samples: recording.samples16k, transcribe: transcribe)
                try Task.checkCancellation()
                retryOutcome = attempt.outcome
                return attempt.text
            },
            accept: { text in
                guard parakeetEngine.ownsRecordedTranscription(
                    transcriptionOwner,
                    expectedRevision: consumedRevision
                ) else { return nil }
                lastEmptyRetryOutcome = retryOutcome
                if let emptyReason = DictationEmptyInferencePolicy.externalEngineEmptyReason(
                    text: text,
                    samples16k: recording.samples16k
                ) {
                    lastEmptyTranscriptionReason = emptyReason
                    return nil
                }
                return text
            },
            classify: { error in
                guard let failureReason = DictationEmptyInferencePolicy.externalEngineFailureReason(
                    for: error,
                    taskCancelled: Task.isCancelled
                ) else { return }
                guard parakeetEngine.ownsRecordedTranscription(
                    transcriptionOwner,
                    expectedRevision: consumedRevision
                ) else { return }
                lastEmptyTranscriptionReason = failureReason
                EventReporter.shared.capture(
                    level: .error,
                    engine: engineName,
                    event: "dictation_transcription_failed",
                    message: error.localizedDescription,
                    context: context
                )
            }
        )
    }

    /// Transcribe again: 16 kHz mono samples from a saved dictation (no input device).
    func transcribeSavedDictation(samples: [Float]) async throws -> String {
        guard !isTranscribingSavedDictation, !isRecording, !isTranscribing else {
            throw NSError(domain: "STTRouter", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Transcription is busy",
            ])
        }
        isTranscribingSavedDictation = true
        defer { isTranscribingSavedDictation = false }
        if selectedModel.isCohere || selectedModel == .tinyASR {
            let resolvedModel = beginForegroundUse(of: selectedModel)
            defer { endForegroundUse(of: resolvedModel) }
            await initializeModel(resolvedModel)
            if resolvedModel == .tinyASR { return try await tinyASR.transcribe(samples, language: TranscriptionLanguagePreferences.tinyASRHint()) }
            if let variant = resolvedModel.cohereVariant {
                return try await transcribeDictationWithCohere(samples, variant: variant)
            }
        }
        return try await transcribeSegment(samples: samples, source: .microphone, model: selectedModel, language: nil)
    }


    func transcribeSegment(
        samples: [Float],
        source: AudioSource,
        model: TranscriptionModelChoice? = nil,
        language: TranscriptionLanguageContext? = nil
    ) async throws -> String {
        let resolvedModel = beginForegroundUse(of: model ?? selectedMeetingModel)
        defer { endForegroundUse(of: resolvedModel) }
        // The meeting pipeline calls this once per diarized segment (hundreds
        // of times for a long recording). Models are loaded once before the
        // pipeline starts (Transcription.ensureModelsReadyForPipeline via
        // MeetingSTTAdapter.prepare), so skip the per-segment initialize
        // round-trip when the engine is already ready; keep it as a safety
        // net for cold callers.
        if !isModelLoaded(for: resolvedModel) {
            await initializeModel(resolvedModel)
        }

        switch resolvedModel {
        case .parakeetTDTv3, .parakeetUltraExperimental:
            if let language, case .explicit = language.selection {
                throw TranscriptionLanguageModelErrors.savedLanguageNeedsLanguageModel()
            }
            guard isModelLoaded(for: resolvedModel) else {
                throw NSError(domain: "STTRouter", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "\(resolvedModel.title) is not loaded"
                ])
            }
            return try await parakeetEngine.transcribeSamples(samples, source: source)
        case .whisperLargeV3Turbo:
            return try await whisperEngine.transcribeSamples(
                samples,
                source: source,
                model: resolvedModel,
                languageCode: language?.languageCode
            )
        case .tinyASR:
            return try await tinyASR.transcribe(samples, language: language?.languageCode)
        case .cohereNano:
            return try await transcribeCohereSegment(samples, variant: .nano, language: language)
        case .cohereTranscribe2B:
            return try await transcribeCohereSegment(samples, variant: .transcribe2B, language: language)
        }
    }

    /// Batch limit for meeting segments (Parakeet 15 s pack; Whisper 30 s windows; nil otherwise).
    func packedSegmentWindowSamples(for model: TranscriptionModelChoice) -> Int? {
        switch model {
        case .parakeetTDTv3:
            return ASRConstants.maxModelSamples - ASRConstants.samplesPerEncoderFrame
        case .whisperLargeV3Turbo:
            return Self.whisperWindowSamples * WhisperMeetingBatchPolicy.windowsPerBatch
        case .tinyASR: return 15 * 16_000
        case .parakeetUltraExperimental, .cohereNano, .cohereTranscribe2B:
            return nil
        }
    }

    /// Whisper's fixed input window: 30 s at 16 kHz.
    private static let whisperWindowSamples = 480_000

    /// Transcribes a batch of meeting segments with Whisper (nil for other models).
    func transcribeWhisperMeetingSegments(
        _ segments: [[Float]],
        source: AudioSource,
        model: TranscriptionModelChoice,
        language: TranscriptionLanguageContext?
    ) async throws -> [String]? {
        let resolvedModel = beginForegroundUse(of: model)
        defer { endForegroundUse(of: resolvedModel) }
        guard resolvedModel.isWhisper else { return nil }
        return try await whisperEngine.transcribeMeetingSegments(
            segments,
            source: source,
            model: resolvedModel,
            languageCode: language?.languageCode
        )
    }

    /// Packed meeting-segment transcription returning timed tokens (nil when unsupported).
    func transcribePackedTokens(
        samples: [Float],
        model: TranscriptionModelChoice,
        language: TranscriptionLanguageContext?
    ) async throws -> [SpeechTimedToken]? {
        let resolvedModel = beginForegroundUse(of: model)
        defer { endForegroundUse(of: resolvedModel) }
        // The meeting adapter splits packed words by their start times,
        // retaining the diarizer’s segment boundaries and speaker labels.
        if resolvedModel == .tinyASR {
            await tinyASR.initialize()
            guard let engine = tinyASR.engine else { return nil }
            let words = try await engine.words(samples, language: language?.languageCode)
            return words.map(\.token)
        }
        guard resolvedModel.parakeetVariant != nil,
              packedSegmentWindowSamples(for: resolvedModel) != nil else { return nil }
        if let language, case .explicit = language.selection { return nil }
        if !isModelLoaded(for: resolvedModel) {
            await initializeModel(resolvedModel)
        }
        guard isModelLoaded(for: resolvedModel) else { return nil }
        return try await parakeetEngine.transcribePackedSamplesWithTokenTimes(samples)
    }

    func resolveLanguage(
        representativeSamples: [[Float]],
        selection: TranscriptionLanguageSelection,
        model: TranscriptionModelChoice
    ) async throws -> TranscriptionLanguageContext {
        let resolvedModel = beginForegroundUse(of: model)
        defer { endForegroundUse(of: resolvedModel) }
        try Task.checkCancellation()
        if resolvedModel == .tinyASR {
            if case .explicit(let code) = selection {
                guard resolvedModel.supportsLanguage(code) else {
                    throw TranscriptionLanguageModelErrors.savedLanguageNeedsLanguageModel()
                }
                return TranscriptionLanguageContext(selection: selection, languageCode: code, resolution: .explicit)
            }
            await initializeRetainedModel(resolvedModel)
            guard let engine = tinyASR.engine else { throw PinnedModelFailure.invalidModel }
            let audio = representativeSamples.prefix(3).flatMap { $0.prefix(160_000) }
            let code = await engine.detect(audio)
            return TranscriptionLanguageContext(selection: selection, languageCode: code,
                                                resolution: code == nil ? .automaticUncertain : .detected)
        }
        if let variant = resolvedModel.cohereVariant {
            return try await resolveCohereLanguage(
                representativeSamples: representativeSamples,
                selection: selection,
                variant: variant
            )
        }
        guard resolvedModel.isWhisper else {
            if case .explicit = selection { throw TranscriptionLanguageModelErrors.savedLanguageNeedsLanguageModel() }
            // Parakeet's native multilingual decoder remains automatic. Its
            // optional Language API only filters scripts, not spoken languages.
            return TranscriptionLanguageContext(selection: selection, languageCode: nil, resolution: .unsupported)
        }
        return try await whisperEngine.resolveLanguage(
            representativeSamples: representativeSamples,
            selection: selection,
            model: resolvedModel
        )
    }

    func cancel() {
        clearActiveRecordingModel()
        parakeetEngine.cancel()
    }

    func finishRecordingModelUse(_ lease: TranscriptionRecordingModelLease?) {
        guard let lease else { return }
        clearActiveRecordingModel(ifMatching: lease)
    }

    func removeTinyASRDownload() async throws -> ModelCacheCleanupResult {
        guard selectedModel != .tinyASR, selectedMeetingModel != .tinyASR,
              !warmupOwnership.hasForegroundUse(of: .tinyASR) else { return .empty }
        return try await tinyASR.removeDownload()
    }

    func cleanup() {
        isShuttingDown = true
        backgroundWarmupGeneration.invalidate()
        backgroundWarmupTask?.cancel()
        backgroundWarmupTask = nil
        warmupOwnership.reset()
        recordingModelOwnership.reset()
        parakeetEngine.cleanup()
        whisperEngine.cleanup()
        tinyASR.release()
        cohereNano.release()
    }


    private func refreshModelDownloadState(
        publishedModel: TranscriptionModelChoice? = nil,
        publishedState: ParakeetModelState? = nil
    ) {
        func currentState(for model: TranscriptionModelChoice) -> ParakeetModelState {
            (publishedModel == model ? publishedState : nil) ?? modelDownloadState(for: model)
        }

        // Skip the redundant @Published reassignment when nothing changed.
        // Background meeting transcription refreshes these states per segment.
        let dictationState = currentState(for: selectedModel)
        if dictationState != modelDownloadState { modelDownloadState = dictationState }

        let meetingState: ParakeetModelState?
        if selectedMeetingModel == selectedModel {
            meetingState = nil
        } else if let variant = selectedMeetingModel.parakeetVariant, variant != parakeetEngine.modelVariant {
            // The inactive variant is not loaded. Avoid probing its files
            // every time the separate dictation engine reports progress.
            meetingState = .notLoaded
        } else {
            meetingState = currentState(for: selectedMeetingModel)
        }
        if meetingState != separateMeetingModelState { separateMeetingModelState = meetingState }
    }

    private func modelDownloadState(
        for model: TranscriptionModelChoice
    ) -> ParakeetModelState {
        switch model {
        case .parakeetTDTv3:
            return parakeetEngine.modelDownloadState(for: .v3)
        case .parakeetUltraExperimental:
            return parakeetEngine.modelDownloadState(for: .ultra)
        case .whisperLargeV3Turbo:
            return whisperEngine.modelDownloadState(for: model)
        case .tinyASR: return tinyASR.state
        case .cohereNano:
            return cohereNano.modelDownloadState(for: .nano)
        case .cohereTranscribe2B:
            return cohereNano.modelDownloadState(for: .transcribe2B)
        }
    }

}
