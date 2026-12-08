import Foundation
import NaturalLanguage
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

/// Cohere Nano's routes through the shared router. Every caller has
/// already taken a foreground lease on `.cohereNano`; a Nano failure is
/// reported as Nano's, never retried on another model under Nano's name.
extension STTRouter {
    /// Cohere Nano's weights are on disk (Settings offers to remove them
    /// while another model is selected).
    var isCohereNanoDownloaded: Bool { cohereNano.isDownloaded }
    var cohereNanoBytesOnDisk: Int64 { cohereNano.bytesOnDisk }

    /// Live and saved dictation: the person's one language when they have
    /// just one, otherwise Nano's own detection, and the cleanup setting
    /// (Cohere's clean style for dictation, verbatim when cleanup is off).
    func transcribeDictationWithCohereNano(_ samples: [Float]) async throws -> String {
        guard cohereNano.isReady() else { throw Self.cohereNanoNotLoadedError }
        let text = try await cohereNano.transcribe(
            samples,
            style: DictationCleanupPreferences.isEnabled() ? .clean : .verbatim,
            languageCode: cohereNano.userLanguageHint()
        )
        return Self.correctedCohereNanoText(text)
    }

    /// Meetings, live meeting text, imports and retries: verbatim, in the
    /// saved or detected language (see `CohereNanoLanguagePolicy`).
    func transcribeCohereNanoSegment(
        _ samples: [Float],
        language: TranscriptionLanguageContext?
    ) async throws -> String {
        let languageCode = try CohereNanoLanguagePolicy.languageCode(
            for: language,
            userHint: cohereNano.userLanguageHint()
        )
        guard cohereNano.isReady() else { throw Self.cohereNanoNotLoadedError }
        do {
            let text = try await cohereNano.transcribe(samples, style: .verbatim, languageCode: languageCode)
            return Self.correctedCohereNanoText(text)
        } catch CohereNanoEngine.Failure.unsupportedLanguage {
            throw TranscriptionLanguageModelErrors.savedLanguageNeedsLanguageModel()
        }
    }

    /// A meeting or import's language, once, from up to three of its speech
    /// windows. Nano doesn't report the language it heard, so each window is
    /// transcribed with no hint and the text is classified on this Mac. The
    /// text stays in memory and is dropped here. Only windows that agree
    /// set a language; mixed or unclear speech keeps per-segment handling.
    func resolveCohereNanoLanguage(
        representativeSamples: [[Float]],
        selection: TranscriptionLanguageSelection
    ) async throws -> TranscriptionLanguageContext {
        let unresolved = TranscriptionLanguageContext(selection: selection, languageCode: nil, resolution: .unsupported)
        if let code = try CohereNanoLanguagePolicy.languageCode(for: unresolved) {
            return TranscriptionLanguageContext(selection: selection, languageCode: code, resolution: .explicit)
        }
        await initializeRetainedModel(.cohereNano)
        guard cohereNano.isReady() else { return unresolved }
        var observations: [String?] = []
        for samples in representativeSamples.prefix(3) {
            try Task.checkCancellation()
            let window = Array(samples.prefix(160_000))
            guard window.count >= 32_000 else {
                observations.append(nil)
                continue
            }
            do {
                let text = try await cohereNano.transcribe(window, style: .verbatim, languageCode: nil)
                let recognizer = NLLanguageRecognizer()
                recognizer.processString(text)
                let best = recognizer.languageHypotheses(withMaximum: 1).first
                observations.append(CohereNanoLanguagePolicy.observation(
                    code: best?.key.rawValue, probability: best?.value, characterCount: text.count
                ))
            } catch {
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                // Detection only advises; a failed window never fails the recording.
                observations.append(nil)
            }
        }
        switch CohereNanoLanguagePolicy.resolve(observations) {
        case .detected(let code):
            return TranscriptionLanguageContext(selection: selection, languageCode: code, resolution: .detected)
        case .multilingual:
            return TranscriptionLanguageContext(selection: selection, languageCode: nil, resolution: .multilingual)
        case .uncertain:
            return TranscriptionLanguageContext(selection: selection, languageCode: nil, resolution: .automaticUncertain)
        }
    }

    /// Deletes Cohere Nano's downloaded weights. Settings offers it only
    /// while another Voice model is selected; a selected or in-use Nano is
    /// refused so a queued job never loses its model.
    func removeCohereNanoDownload() async throws {
        guard selectedModel != .cohereNano, !warmupOwnership.hasForegroundUse(on: .cohereNano) else {
            throw CohereNanoEngine.Failure.inUse
        }
        defer { objectWillChange.send() }
        try await cohereNano.removeDownload()
    }

    private static var cohereNanoNotLoadedError: NSError {
        NSError(domain: "STTRouter", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "\(TranscriptionModelChoice.cohereNano.title) model not loaded"
        ])
    }

    private static func correctedCohereNanoText(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? trimmed : CustomDictionaryTextProcessor.apply(to: trimmed)
    }
}
