// MeetingSTTAdapter.swift
// Adapts the app-owned STTRouter to TranscriptedCore's SpeechToTextEngine.

import Combine
import FluidAudio
import Foundation
import TranscriptedCore

@available(macOS 14.0, *)
@MainActor
final class MeetingSTTAdapter: ObservableObject, SpeechToTextEngine {

    private let router: STTRouter
    private var requestedModel: TranscriptionModelChoice?
    private var preparedModel: TranscriptionModelChoice?
    private var preparedLeaseModel: TranscriptionModelChoice?
    private var activeJobModel: TranscriptionModelChoice?
    private var preparationGeneration = TranscriptionModelPreparationGeneration()
    private var pendingModelOwnership = TranscriptionPendingModelOwnership()

    init(router: STTRouter) {
        self.router = router
    }

    // MARK: - SpeechToTextEngine

    var isReady: Bool {
        router.isModelLoaded(for: preparedModel ?? router.selectedMeetingModel)
    }

    var selectedModel: TranscriptionModelChoice {
        router.selectedMeetingModel
    }

    var transcriptionEngineDescriptor: SpeechTranscriptionEngineDescriptor {
        let model = preparedModel ?? router.selectedMeetingModel
        return SpeechTranscriptionEngineDescriptor(
            identifier: model.transcriptionEngineIdentifier,
            displayName: model.transcriptionEngineDisplayName
        )
    }

    func isReady(for model: TranscriptionModelChoice) -> Bool {
        router.isModelLoaded(for: model)
    }

    func initialize() async {
        await prepare(model: selectedModel)
    }

    func prepare(model: TranscriptionModelChoice) async {
        await prepare(model: model, retainForNextJob: false)
    }

    func prepare(
        model: TranscriptionModelChoice,
        retainForNextJob: Bool
    ) async {
        // A queued job's prepared lease wins over disposable background
        // warmup. The queue will transfer or discard it explicitly.
        if !retainForNextJob,
           preparedLeaseModel != nil || pendingModelOwnership.activeLease != nil {
            return
        }

        selectPreparedModel(model)
        guard activeJobModel == nil, requestedModel == model else { return }

        let generation = preparationGeneration.begin()
        let resolvedModel: TranscriptionModelChoice
        let pendingLease: TranscriptionPendingModelLease?
        if retainForNextJob {
            resolvedModel = router.retainModelForForegroundUse(model)
            let replacement = pendingModelOwnership.replace(
                with: resolvedModel,
                generation: generation
            )
            pendingLease = replacement.lease
            if let replacedModel = replacement.replacedModel {
                router.releaseModelFromForegroundUse(replacedModel)
            }
            await router.initializeRetainedModel(resolvedModel)
        } else {
            pendingLease = nil
            resolvedModel = await router.initialize(model: model)
        }

        guard
            !Task.isCancelled,
            preparationGeneration.isCurrent(generation),
            activeJobModel == nil,
            requestedModel == model,
            router.isModelLoaded(for: resolvedModel)
        else {
            if let pendingLease {
                releasePendingLease(ifMatching: pendingLease)
            }
            return
        }

        if let pendingLease {
            guard let promotedModel = pendingModelOwnership.take(ifMatching: pendingLease) else {
                return
            }
            releasePreparedLease()
            preparedModel = promotedModel
            preparedLeaseModel = promotedModel
            return
        }

        releasePreparedLease()
        preparedModel = resolvedModel
        preparedLeaseModel = nil
    }

    func hasPreparedLease(for requestedModel: TranscriptionModelChoice) -> Bool {
        guard self.requestedModel == requestedModel, let preparedLeaseModel else {
            return false
        }
        return router.isModelLoaded(for: preparedLeaseModel)
    }

    func selectPreparedModel(_ model: TranscriptionModelChoice) {
        guard activeJobModel == nil else { return }
        guard
            requestedModel != model
                || (preparedLeaseModel == nil && preparedModel != model)
        else { return }

        preparationGeneration.invalidate()
        releasePendingLease()
        releasePreparedLease()
        requestedModel = model
        preparedModel = model
    }

    func beginTranscriptionJob() {
        guard activeJobModel == nil else { return }
        preparationGeneration.invalidate()
        releasePendingLease()

        if let preparedLeaseModel {
            self.preparedLeaseModel = nil
            activeJobModel = preparedLeaseModel
            preparedModel = preparedLeaseModel
            return
        }

        let model = preparedModel ?? router.selectedMeetingModel
        let resolvedModel = router.retainModelForForegroundUse(model)
        activeJobModel = resolvedModel
        preparedModel = resolvedModel
    }

    func finishTranscriptionJob() {
        guard let activeJobModel else { return }
        self.activeJobModel = nil
        router.releaseModelFromForegroundUse(activeJobModel)
    }

    func discardPreparedModel() {
        guard activeJobModel == nil else { return }
        preparationGeneration.invalidate()
        releasePendingLease()
        releasePreparedLease()
        requestedModel = nil
        preparedModel = nil
    }

    func transcribeSegment(samples: [Float], source: AudioSource) async throws -> String {
        let model = activeJobModel ?? preparedModel ?? router.selectedMeetingModel
        return try await Self.timed(samples: samples, model: model) {
            try await router.transcribeSegment(samples: samples, source: source, model: model)
        }
    }

    /// Whisper and Cohere Nano read the language windows
    /// (STTRouter.resolveLanguage); Parakeet ignores them, so the pipeline
    /// skips the scan.
    var usesRepresentativeLanguageSamples: Bool {
        let model = activeJobModel ?? preparedModel ?? router.selectedMeetingModel
        return model.isWhisper || model == .cohereNano
    }

    func resolveLanguage(
        representativeSamples: [[Float]],
        selection: TranscriptionLanguageSelection
    ) async throws -> TranscriptionLanguageContext {
        let model = activeJobModel ?? preparedModel ?? router.selectedMeetingModel
        return try await router.resolveLanguage(
            representativeSamples: representativeSamples,
            selection: selection,
            model: model
        )
    }

    func transcribeSegment(
        samples: [Float],
        source: AudioSource,
        language: TranscriptionLanguageContext
    ) async throws -> String {
        let model = activeJobModel ?? preparedModel ?? router.selectedMeetingModel
        return try await Self.timed(samples: samples, model: model) {
            try await router.transcribeSegment(
                samples: samples, source: source, model: model, language: language
            )
        }
    }

    var packedSegmentWindowSamples: Int? {
        guard Self.packingEnabled else { return nil }
        return router.packedSegmentWindowSamples(for: activeJobModel ?? preparedModel ?? router.selectedMeetingModel)
    }

    func transcribePackedSegments(
        _ segments: [[Float]],
        source: AudioSource,
        language: TranscriptionLanguageContext
    ) async throws -> [String]? {
        guard Self.packingEnabled, segments.count > 1 else { return nil }
        let model = activeJobModel ?? preparedModel ?? router.selectedMeetingModel
        if model.isWhisper {
            return try await transcribeWhisperBatch(segments, source: source, model: model, language: language)
        }
        let layout = SpeechSegmentPacking.layout(segments)
        let start = ProcessInfo.processInfo.systemUptime
        let recordCall = {
            MeetingPipelineTimings.current?.addSpeechToTextCall(
                seconds: ProcessInfo.processInfo.systemUptime - start,
                inputSeconds: Double(layout.samples.count) / 16_000,
                model: model.rawValue
            )
        }
        let packedTokens: [TimedTranscriptToken]?
        do {
            let speechTokens = try await router.transcribePackedTokens(
                samples: layout.samples,
                model: model,
                language: language
            )
            packedTokens = speechTokens.map(MeetingTimedTokenBridge.coreTokens)
        } catch {
            // A packed call that throws still spent its time before the fallback.
            recordCall()
            throw error
        }
        guard let tokens = packedTokens else { return nil }
        recordCall()
        return SpeechSegmentPacking.split(tokens: tokens, ranges: layout.ranges)
            .map { $0.isEmpty ? $0 : CustomDictionaryTextProcessor.apply(to: $0) }
    }

    /// Whisper's batch: the segments run one by one rather than packed into
    /// one window, so the text per segment is what one-by-one calls return.
    private func transcribeWhisperBatch(
        _ segments: [[Float]],
        source: AudioSource,
        model: TranscriptionModelChoice,
        language: TranscriptionLanguageContext
    ) async throws -> [String]? {
        let start = ProcessInfo.processInfo.systemUptime
        let recordCall = {
            MeetingPipelineTimings.current?.addSpeechToTextCall(
                seconds: ProcessInfo.processInfo.systemUptime - start,
                inputSeconds: Double(segments.reduce(0) { $0 + $1.count }) / 16_000,
                model: model.rawValue
            )
        }
        let texts: [String]?
        do {
            texts = try await router.transcribeWhisperMeetingSegments(
                segments,
                source: source,
                model: model,
                language: language
            )
        } catch {
            // A batch that throws still spent its time before the fallback.
            recordCall()
            throw error
        }
        if texts != nil { recordCall() }
        return texts
    }

    /// Packing is on unless `TRANSCRIPTED_MEETING_STT_PACKING=0`, which turns
    /// it off for a before/after speed comparison or if it ever misbehaves.
    static var packingEnabled: Bool {
        ProcessInfo.processInfo.environment["TRANSCRIPTED_MEETING_STT_PACKING"] != "0"
    }

    /// Adds one speech-to-text call to the meeting job's timings, when a job
    /// bound a recorder. Includes any wait for the shared speech model.
    private static func timed(
        samples: [Float],
        model: TranscriptionModelChoice,
        _ body: () async throws -> String
    ) async throws -> String {
        guard let timings = MeetingPipelineTimings.current else { return try await body() }
        let start = ProcessInfo.processInfo.systemUptime
        defer {
            timings.addSpeechToTextCall(
                seconds: ProcessInfo.processInfo.systemUptime - start,
                inputSeconds: Double(samples.count) / 16_000,
                model: model.rawValue
            )
        }
        return try await body()
    }

    func cleanup() {
        // The activeCount sink is the only place a job ends.
        discardPreparedModel()
    }

    private func releasePreparedLease() {
        guard let preparedLeaseModel else { return }
        self.preparedLeaseModel = nil
        router.releaseModelFromForegroundUse(preparedLeaseModel)
    }

    private func releasePendingLease(
        ifMatching lease: TranscriptionPendingModelLease? = nil
    ) {
        let model: TranscriptionModelChoice?
        if let lease {
            model = pendingModelOwnership.take(ifMatching: lease)
        } else {
            model = pendingModelOwnership.takeActiveModel()
        }
        guard let model else { return }
        router.releaseModelFromForegroundUse(model)
    }
}
