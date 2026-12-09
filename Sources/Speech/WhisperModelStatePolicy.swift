import Foundation

/// A shared Whisper engine's publication belongs to one concrete model.
enum WhisperModelStatePolicy {
    static func state(
        for requested: TranscriptionModelChoice,
        owner: TranscriptionModelChoice?,
        storedState: ParakeetModelState,
        emittedState: ParakeetModelState? = nil
    ) -> ParakeetModelState {
        guard requested.isWhisper, requested == owner else { return .notLoaded }
        return emittedState ?? storedState
    }
}

/// A shared Cohere engine's publication belongs to one concrete variant.
/// Non-owner variants report `.cached` or `.notLoaded` from disk so switching
/// between Cohere Nano and Cohere Transcribe 2B never flashes the other's
/// `.ready` or `.downloading` state.
enum CohereModelStatePolicy {
    static func state(
        for requested: CohereModelVariant,
        owner: CohereModelVariant?,
        storedState: ParakeetModelState,
        emittedState: ParakeetModelState? = nil,
        isDownloaded: Bool
    ) -> ParakeetModelState {
        guard requested == owner else { return isDownloaded ? .cached : .notLoaded }
        return emittedState ?? storedState
    }
}
