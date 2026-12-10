import Foundation
import AVFoundation

// MARK: - Display Status for UI (Goal-Gradient Effect)
// Users are more motivated when they can see visible progress
// Simplified to 4 user-focused phases for cognitive clarity

public enum DisplayStatus: Equatable {
    case idle

    // Processing phases
    case gettingReady                    // 0-15%: Loading audio, initial setup
    case transcribing(progress: Double)  // 15-75%: Active transcription
    case finishing                       // 95-100%: Saving, final steps

    // Completion states
    case transcriptSaved                 // Complete — transcript saved
    case failed(message: String)         // Error state
    /// A live recording so short and empty that it was an accidental start.
    /// Its audio was deleted and no failed row was kept; hosts treat this
    /// like a cancel, not a failure.
    case discardedAccidentalStart
    /// A live meeting held less speech than the person's "skip meetings with
    /// no real talk" minimum. Nothing was saved and its scratch audio is gone;
    /// hosts show a calm notice, not an error.
    case skippedLowSpeech

    /// Computed progress value (0.0 to 1.0) for UI progress bar
    public var progress: Double {
        switch self {
        case .idle:
            return 0.0
        case .gettingReady:
            return 0.10
        case .transcribing(let p):
            // Map transcription progress (0-1) to (0.15-0.75)
            return 0.15 + (p * 0.60)
        case .finishing:
            return 0.97
        case .transcriptSaved:
            return 1.0
        case .failed, .discardedAccidentalStart, .skippedLowSpeech:
            return 0.0
        }
    }

    /// Whether this is a "processing" state (show progress indicator)
    public var isProcessing: Bool {
        switch self {
        case .gettingReady, .transcribing, .finishing:
            return true
        default:
            return false
        }
    }
}
