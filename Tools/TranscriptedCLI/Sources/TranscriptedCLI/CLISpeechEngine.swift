#if TRANSCRIPTEDCLI_WITH_TRANSCRIPTION
import ArgumentParser
import FluidAudio
import Foundation

struct CLISpeechResult {
    let text: String
    let segments: [TranscribeSegment]
    let confidence: Double

    init(text: String, segments: [TranscribeSegment], confidence: Double = 0) {
        self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.segments = segments
        self.confidence = confidence
    }
}

/// One loaded model per invocation, shared across files or diarized segments.
enum CLISpeechEngine {
    case parakeetManager(AsrManager)
    case cohere(CohereModelVariant, String?)
    #if TRANSCRIPTEDCLI_WITH_MEETING_IMPORT
    case whisper(CLIWhisper)
    #endif
    #if canImport(CTinyASR)
    case tiny(TinyASREngine, String?)
    #endif

    var parakeet: AsrManager? {
        if case .parakeetManager(let manager) = self { return manager }
        return nil
    }

    static func load(_ selection: CLISpeechSelection, log: (String) -> Void) async throws -> Self {
        let model = selection.model
        let root = FileManager.default.transcriptedAppSupportRootURL
        let engine: Self
        switch model {
        case .parakeetTDTv3:
            engine = .parakeetManager(try await TranscribeModelResolver.loadManager(modelsDir: selection.modelsDir, log: log))
        case .parakeetUltraExperimental:
            guard let relativePath = ParakeetModelVariant.ultra.localInstallRelativePath else {
                throw CLISpeechSelection.missing(model)
            }
            let directory = selection.modelsDir.map { URL(fileURLWithPath: $0) }
                ?? root.appendingPathComponent("models").appendingPathComponent(relativePath)
            guard CLISpeechSelection.hasUltraMarker(directory.path),
                  ParakeetLocalModelPolicy.loadedFileNames.allSatisfy({
                      FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
                  }) else { throw CLISpeechSelection.missing(model) }
            let models = try await ParakeetLocalModelLoader.load(from: directory)
            try ParakeetLocalModelPolicy.verifyLoadedFromLocalInstall(variant: .ultra, directory: directory)
            let manager = AsrManager()
            try await manager.loadModels(models)
            engine = .parakeetManager(manager)
        case .cohereNano, .cohereTranscribe2B:
            let variant: CohereModelVariant = model == .cohereNano ? .nano : .transcribe2B
            guard CohereNanoEngine.shared.isDownloaded(variant) else { throw CLISpeechSelection.missing(model) }
            if let refusal = TranscriptionModelVisibilityPolicy.cohereLoadRefusal(for: variant) {
                throw ValidationError(refusal)
            }
            do {
                try await CohereNanoEngine.shared.loadInstalled(variant)
            } catch is PinnedModelFailure {
                throw CLISpeechSelection.missing(model)
            } catch CohereNanoEngine.Failure.unavailable {
                throw ValidationError("Could not load \(model.title). Use the CLI bundled with the latest Transcripted.app for the Cohere runtime.")
            }
            engine = .cohere(variant, selection.language)
        case .whisperLargeV3Turbo:
            #if TRANSCRIPTEDCLI_WITH_MEETING_IMPORT
            engine = .whisper(try await CLIWhisper.load(root: root, language: selection.language))
            #else
            throw ValidationError("Whisper needs the CLI bundled with Transcripted.app. Download Whisper in Settings → Voice model. Valid models: \(CLISpeechSelection.names).")
            #endif
        case .tinyASR:
            #if canImport(CTinyASR)
            do {
                engine = .tiny(try await TinyASREngine.load(allowDownload: false) { _ in }, selection.language)
            } catch is PinnedModelFailure {
                throw CLISpeechSelection.missing(model)
            }
            #else
            throw ValidationError("TinyASR needs the CLI bundled with Transcripted.app. Download TinyASR in Settings → Voice model. Valid models: \(CLISpeechSelection.names).")
            #endif
        }
        log("Speech model: \(model.title) (\(model.rawValue))")
        return engine
    }

    func transcribe(_ samples: [Float]) async throws -> CLISpeechResult {
        switch self {
        case .parakeetManager(let manager):
            // Parakeet rejects clips under one second. Reset its decoder per input.
            var audio = samples
            if audio.count < 16_000 { audio.append(contentsOf: repeatElement(0, count: 16_000 - audio.count)) }
            var state = try TdtDecoderState(decoderLayers: await manager.decoderLayerCount)
            let result = try await manager.transcribeWithEdgeRecovery(audio, decoderState: &state)
            let tokens = (result.tokenTimings ?? []).map {
                TranscribeToken(text: $0.token.replacingOccurrences(of: "\u{2581}", with: " "),
                                startSeconds: $0.startTime, endSeconds: $0.endTime)
            }
            return CLISpeechResult(text: result.text, segments: TranscribeOutputBuilder.segments(from: tokens),
                                   confidence: Double(result.confidence))
        case .cohere(let variant, let language):
            let result = try await CohereNanoEngine.shared.transcribe(
                samples, variant: variant, style: .verbatim, languageCode: language)
            if let reason = result.partialReason {
                throw ValidationError("\(variant.modelChoice.title) returned partial text (\(reason.rawValue)). Split the input into shorter clips.")
            }
            // The app's native bridge returns text only. Keep the actual clip
            // boundaries rather than fabricating word timestamps.
            let segments = result.text.isEmpty ? [] : [
                TranscribeSegment(text: result.text, startSeconds: 0, endSeconds: Double(samples.count) / 16_000)
            ]
            return CLISpeechResult(text: result.text, segments: segments)
        #if TRANSCRIPTEDCLI_WITH_MEETING_IMPORT
        case .whisper(let pipe):
            return try await pipe.transcribe(samples)
        #endif
        #if canImport(CTinyASR)
        case .tiny(let engine, let language):
            let words = try await engine.words(samples, language: language)
            let tokens = words.map { TranscribeToken(text: $0.token.text, startSeconds: $0.start, endSeconds: $0.end) }
            return CLISpeechResult(text: TinyASROutput.text(words), segments: TranscribeOutputBuilder.segments(from: tokens))
        #endif
        }
    }
}
#endif
