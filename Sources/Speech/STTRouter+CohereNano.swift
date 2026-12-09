import Foundation
import NaturalLanguage
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

/// Cohere Transcribe 2 (Nano and 2B) routes through the shared router. Every
/// caller has already taken a foreground lease on `.cohere`; a Cohere failure
/// is reported as that model's, never retried on another model under its name.
extension STTRouter {
    /// Whether a Cohere variant's weights are on disk (Settings offers to
    /// remove unused downloads while another model is selected).
    func isCohereDownloaded(for variant: CohereModelVariant) -> Bool {
        cohereNano.isDownloaded(for: variant)
    }

    func cohereBytesOnDisk(for variant: CohereModelVariant) -> Int64 {
        cohereNano.bytesOnDisk(for: variant)
    }

    /// Live and saved dictation: the person's one language when they have
    /// just one, otherwise Cohere's own detection, and the cleanup setting
    /// (Cohere's clean style for dictation, verbatim when cleanup is off).
    func transcribeDictationWithCohere(_ samples: [Float], variant: CohereModelVariant) async throws -> String {
        guard cohereNano.isReady(for: variant) else { throw Self.cohereNotLoadedError(for: variant) }
        let text = try await cohereNano.transcribe(
            samples,
            variant: variant,
            style: DictationCleanupPreferences.isEnabled() ? .clean : .verbatim,
            languageCode: cohereNano.userLanguageHint()
        )
        return Self.correctedCohereText(text)
    }

    /// Meetings, live meeting text, imports and retries: verbatim, in the
    /// saved or detected language (see `CohereNanoLanguagePolicy`).
    func transcribeCohereSegment(
        _ samples: [Float],
        variant: CohereModelVariant,
        language: TranscriptionLanguageContext?
    ) async throws -> String {
        let languageCode = try CohereNanoLanguagePolicy.languageCode(
            for: language,
            userHint: cohereNano.userLanguageHint()
        )
        guard cohereNano.isReady(for: variant) else { throw Self.cohereNotLoadedError(for: variant) }
        do {
            let text = try await cohereNano.transcribe(
                samples,
                variant: variant,
                style: .verbatim,
                languageCode: languageCode
            )
            return Self.correctedCohereText(text)
        } catch CohereNanoEngine.Failure.unsupportedLanguage {
            throw TranscriptionLanguageModelErrors.savedLanguageNeedsLanguageModel()
        }
    }

    /// A meeting or import's language, once, from up to three of its speech
    /// windows. Cohere doesn't report the language it heard, so each window is
    /// transcribed with no hint and the text is classified on this Mac. The
    /// text stays in memory and is dropped here. Only windows that agree
    /// set a language; mixed or unclear speech keeps per-segment handling.
    func resolveCohereLanguage(
        representativeSamples: [[Float]],
        selection: TranscriptionLanguageSelection,
        variant: CohereModelVariant
    ) async throws -> TranscriptionLanguageContext {
        let unresolved = TranscriptionLanguageContext(selection: selection, languageCode: nil, resolution: .unsupported)
        if let code = try CohereNanoLanguagePolicy.languageCode(for: unresolved) {
            return TranscriptionLanguageContext(selection: selection, languageCode: code, resolution: .explicit)
        }
        await initializeRetainedModel(variant.modelChoice)
        guard cohereNano.isReady(for: variant) else { return unresolved }
        var observations: [String?] = []
        for samples in representativeSamples.prefix(3) {
            try Task.checkCancellation()
            let window = Array(samples.prefix(160_000))
            guard window.count >= 32_000 else {
                observations.append(nil)
                continue
            }
            do {
                let text = try await cohereNano.transcribe(
                    window,
                    variant: variant,
                    style: .verbatim,
                    languageCode: nil
                )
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

    /// Deletes a Cohere variant's downloaded weights. Settings offers it only
    /// while another Voice model is selected; a selected or in-use variant is
    /// refused so a queued job never loses its model.
    func removeCohereDownload(for variant: CohereModelVariant) async throws {
        let model = variant.modelChoice
        guard selectedModel != model, !warmupOwnership.hasForegroundUse(of: model) else {
            throw CohereNanoEngine.Failure.inUse(variant)
        }
        defer { objectWillChange.send() }
        try await cohereNano.removeDownload(variant: variant) { [weak self] in
            guard let self else { return false }
            return self.selectedModel != model && !self.warmupOwnership.hasForegroundUse(of: model)
        }
    }

    /// Storage > Free up space: the same removal, while another Voice model
    /// is selected. A variant that became selected, is in use or is
    /// downloading meanwhile is kept, and nothing is reported removed.
    func removeCohereDownloadForCleanup(_ variant: CohereModelVariant) async throws -> ModelCacheCleanupResult {
        let bytes = cohereBytesOnDisk(for: variant)
        guard bytes > 0 else { return .empty }
        do {
            try await removeCohereDownload(for: variant)
        } catch CohereNanoEngine.Failure.inUse(_), CohereNanoEngine.Failure.installInProgress(_) {
            return .empty
        }
        return ModelCacheCleanupResult(removedBytes: bytes, removedNames: ["\(variant.modelChoice.title) model"])
    }

    private static func cohereNotLoadedError(for variant: CohereModelVariant) -> NSError {
        NSError(domain: "STTRouter", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "\(variant.modelChoice.title) model not loaded"
        ])
    }

    private static func correctedCohereText(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? trimmed : CustomDictionaryTextProcessor.apply(to: trimmed)
    }
}
