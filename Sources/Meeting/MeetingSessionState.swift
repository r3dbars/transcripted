// MeetingSessionState.swift
// Case names are stable: this state is logged by name (`DiagnosticsTrail`), so never rename them.
enum MeetingSessionState: Equatable {
    case idle                // Models not loaded, no recording
    case loadingModels       // ensureModelsReady() in flight
    case ready               // Models loaded, ready to record
    case startingRecording   // capture.startRecording() in flight (mic engaging)
    case recording           // Capture in progress (steady state)
    case stoppingRecording   // stop/cancel/termination capture teardown in flight
    case transcribing        // Background transcription or speaker naming running
    case error(String)       // Fatal error — see message
}

extension MeetingSessionState {
    var diagnosticName: String {
        switch self {
        case .idle: return "idle"
        case .loadingModels: return "loading_models"
        case .ready: return "ready"
        case .startingRecording: return "starting_recording"
        case .recording: return "recording"
        case .stoppingRecording: return "stopping_recording"
        case .transcribing: return "transcribing"
        case .error: return "error"
        }
    }

    /// Preserves the existing event-context spellings without changing the
    /// diagnostic/control names or including an associated error message.
    var legacyEventName: String {
        switch self {
        case .loadingModels: return "loadingModels"
        case .startingRecording: return "startingRecording"
        case .stoppingRecording: return "stoppingRecording"
        default: return diagnosticName
        }
    }
}
