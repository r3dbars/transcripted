import Foundation

// MARK: - Failure classification: pipeline errors to PipelineErrorKind and display copy

extension TranscriptionTaskManager {
    public static func safeFailureDiagnosticMessage(for error: Error) -> String {
        failureClassification(for: error).message
    }

    /// Everything a failure call site publishes for a thrown pipeline error,
    /// derived from one classification pass.
    struct FailurePresentation {
        let displayMessage: String
        let diagnosticMessage: String
        /// The narrow typed kind that gets PERSISTED — see `failureKind(for:)`.
        /// nil for anything that didn't arrive as a genuine typed `PipelineError`,
        /// even though `displayMessage` still uses the broad text classification.
        let errorKind: PipelineErrorKind?
    }

    /// Classifies `error` once and routes the resulting `PipelineErrorKind`
    /// through the per-flow `PipelineFailureDisplayCopy` table, instead of
    /// re-deriving the failure bucket by string-matching the diagnostic
    /// message it just produced.
    static func failurePresentation(for error: Error, flow: PipelineFailureDisplayCopy.Flow) -> FailurePresentation {
        let classification = failureClassification(for: error)
        return FailurePresentation(
            displayMessage: displayMessage(for: classification, flow: flow),
            diagnosticMessage: classification.message,
            errorKind: failureKind(for: error)
        )
    }

    /// Typed classification to PERSIST as `FailedTranscription.errorKind` —
    /// deliberately narrower than `safeFailureDiagnosticMessage(for:)`.
    /// Non-nil only for a genuine typed `PipelineError` (not `.unknown`): the broad
    /// display text net must never leak into persisted `errorKind`, which retry logic trusts.
    public static func failureKind(for error: Error) -> PipelineErrorKind? {
        guard let pipelineError = error as? PipelineError else { return nil }
        switch pipelineError {
        case .emptyAudioFile:
            return .emptyAudioFile
        case .microphoneAudioUnusable:
            return .microphoneAudioUnusable
        case .noSpeechDetected:
            return .noSpeechDetected
        case .recordingTooShort:
            return .recordingTooShort
        case .invalidAudioFormat:
            return .invalidAudioFormat
        case .missingSystemAudio:
            return .missingSystemAudio
        case .modelNotLoaded:
            return .modelNotLoaded
        case .modelInferenceFailed:
            // Every current throw site is a transcription-model failure.
            return .transcriptionInferenceFailed
        case .saveFailed:
            return .saveFailed
        case .unknown:
            // Free text wrapped in a PipelineError case, not a real typed
            // classification — treat it like any other untyped error.
            return nil
        }
    }

    /// Backs `safeFailureDiagnosticMessage(for:)` and the display-copy routing
    /// in `failurePresentation(for:flow:)`. Its `kind` half is the BROAD
    /// display classification — it is deliberately NOT the source of
    /// `failureKind(for:)` above, which uses its own narrower, typed-only
    /// switch instead of this text-inclusive one.
    private static func failureClassification(for error: Error) -> (kind: PipelineErrorKind, message: String) {
        if let pipelineError = error as? PipelineError {
            switch pipelineError {
            case .emptyAudioFile:
                return (.emptyAudioFile, "Empty audio file")
            case .microphoneAudioUnusable:
                return (.microphoneAudioUnusable, "Microphone audio was not usable")
            case .noSpeechDetected:
                return (.noSpeechDetected, "No speech detected")
            case .recordingTooShort:
                return (.recordingTooShort, "Recording too short")
            case .invalidAudioFormat:
                return (.invalidAudioFormat, "Invalid audio format")
            case .missingSystemAudio:
                return (.missingSystemAudio, PipelineError.missingSystemAudio.localizedDescription)
            case .modelNotLoaded(let model):
                return (.modelNotLoaded, "\(model) model not loaded")
            case .modelInferenceFailed(let model, _):
                return (.transcriptionInferenceFailed, "\(model) inference failed")
            case .saveFailed:
                return (.saveFailed, "Failed to save transcript")
            case .unknown(let underlying):
                return failureClassification(forText: underlying)
            }
        }

        return failureClassification(forText: error.localizedDescription)
    }

    private static func displayMessage(
        for classification: (kind: PipelineErrorKind, message: String),
        flow: PipelineFailureDisplayCopy.Flow
    ) -> String {
        if classification.message == PipelineFailureDisplayCopy.languageModelGuidance {
            return PipelineFailureDisplayCopy.languageModelGuidance
        }
        return PipelineFailureDisplayCopy.message(for: classification.kind, flow: flow)
    }

    private static func failureClassification(forText message: String) -> (kind: PipelineErrorKind, message: String) {
        let normalized = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if normalized.contains("transcription already in progress") {
            return (.transcriptionAlreadyInProgress, "Transcription already in progress")
        }

        // Checked before the inference bucket below, which would otherwise
        // file this under "whisper" and show a vague model failure.
        if PipelineFailureDisplayCopy.isLanguageModelGuidance(normalized) {
            return (.pipelineFailed, PipelineFailureDisplayCopy.languageModelGuidance)
        }

        if normalized.contains(anyOf: [
            "system audio is required",
            "system audio recording",
            "screen recording",
        ]) {
            return (.missingSystemAudio, PipelineError.missingSystemAudio.localizedDescription)
        }

        if normalized.contains(anyOf: [
            "recording too short",
            "audio file is too short",
            "saved audio is too short",
            "audio is too short",
            "recording is too short",
            "too short to transcribe",
            "at least 1 second",
            "at least 2 seconds",
            "at least one second",
            "at least two seconds",
        ]) && (normalized.contains("audio") || normalized.contains("recording")) {
            return (.recordingTooShort, "Recording too short")
        }

        if normalized.contains(anyOf: [
            "empty audio",
            "empty audio file",
            "no samples recorded",
        ]) {
            return (.emptyAudioFile, "Empty audio file")
        }

        if normalized.contains(anyOf: [
            "no speech detected",
            "no speech was found",
        ]) {
            return (.noSpeechDetected, "No speech detected")
        }

        if normalized.contains(anyOf: [
            "invalid audio",
            "invalid audio data",
            "invalid audio format",
            "audio file has an invalid sample rate or channel count",
            "avaudiofile",
            "avfaudio error",
            "com.apple.coreaudio.avfaudio",
            "coreaudio error",
            "failed to create avaudioconverter",
        ]) {
            return (.invalidAudioFormat, "Invalid audio format")
        }

        if normalized.contains(anyOf: [
            "failed to save",
            "could not write transcript",
            "permission denied",
        ]) {
            return (.saveFailed, "Failed to save transcript")
        }

        if normalized.contains(anyOf: [
            "model not loaded",
            "models were not ready",
            "model failed to load",
            "speech model failed to load",
        ]) {
            return (.modelNotLoaded, "Model not loaded")
        }

        if normalized.contains(anyOf: [
            "pyannote",
            "sortformer",
            "wespeaker",
            "diarization",
        ]) {
            return (.diarizationFailed, "Diarization failed")
        }

        if normalized.contains(anyOf: [
            "asr",
            "core ml",
            "coreml",
            "failed to transcribe",
            "fluid",
            "inference",
            "mlmodel",
            "multiarray",
            "parakeet",
            "prediction",
            "preprocessor",
            "transcription failed",
            "whisper",
        ]) {
            return (.transcriptionInferenceFailed, "Transcription inference failed")
        }

        return (.pipelineFailed, "Pipeline failed")
    }

    // Text-based display-copy entry points, kept only for diagnostic strings
    // that arrive without the original error in hand. The production failure
    // paths classify the thrown error directly via `failurePresentation(for:flow:)`;
    // these reuse the same text classifier + kind table rather than a separate
    // string-matching chain.

    static func importedAudioFailureDisplayMessage(forDiagnosticMessage message: String) -> String {
        displayMessage(for: failureClassification(forText: message), flow: .importedAudio)
    }

    static func savedAudioRetranscriptionFailureDisplayMessage(forDiagnosticMessage message: String) -> String {
        displayMessage(for: failureClassification(forText: message), flow: .savedAudioRetranscription)
    }
}

private extension String {
    func contains(anyOf fragments: [String]) -> Bool {
        fragments.contains(where: contains)
    }
}
