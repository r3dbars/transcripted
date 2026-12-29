/// Core starts the tap and mic concurrently. A tap failure can arrive before
/// the mic graph has even finished starting. Keep the original deadline.
enum MeetingStartSystemAudioFallback: Equatable {
    case normal
    case waitForMic
    case keepMic
    case neitherReady

    static func decide(
        requiresSystemAudio: Bool,
        isRecording: Bool,
        micFileReady: Bool,
        micStreaming: Bool,
        systemStreaming: Bool,
        failureStage: String,
        hasError: Bool,
        stopInFlight: Bool,
        deadlineReached: Bool
    ) -> Self {
        guard requiresSystemAudio, !systemStreaming else { return .normal }
        let tapFailed = failureStage == "system_audio"
        guard tapFailed || (failureStage == "unknown" && !hasError && deadlineReached) else {
            return .normal
        }
        // A terminal mic graph error can leave the earlier tap stage in
        // place. Core has already started teardown, so no mic can arrive.
        if stopInFlight { return .neitherReady }
        if isRecording && micFileReady && micStreaming { return .keepMic }
        return deadlineReached ? .neitherReady : .waitForMic
    }

    static let neitherReadyMessage = "Neither the microphone nor call audio started. Check your input and output in Sound settings, then try again."
}
