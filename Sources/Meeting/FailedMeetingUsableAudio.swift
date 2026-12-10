import Foundation

/// Whether a failed row's surviving audio actually contains something to
/// transcribe.
/// `FailedMeetingStore` resolves it off the main actor via `FailedRecordingSignalProbe`.
enum FailedMeetingUsableAudio: Equatable {
    /// Not probed yet. Callers should stay optimistic and keep retry offered —
    /// that matches the previous behavior, and an action that appears a moment
    /// later reads as a glitch.
    case unknown
    /// At least one surviving file has audible signal.
    case present
    /// Probed, and nothing on disk holds audible signal. Retrying could only
    /// reproduce the original failure.
    case absent
}
