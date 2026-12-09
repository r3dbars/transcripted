import Foundation

@available(macOS 14.0, *)
extension MeetingSessionController {
    /// Ends the auto-started mark on a recording. An explicit Stop or
    /// Discard of an auto-started recording declines the rest of that call,
    /// so the detector won't start it again (`MeetingAutoRecordPolicy`).
    func finishAutoStartedRecording(stopReason: StopReason? = nil, cancelReason: RecordingCancelReason? = nil) {
        if MeetingAutoRecordPolicy.recordsDeclineOnEnd(
            wasAutoStarted: activeRecordingWasAutoStarted,
            stopReason: stopReason?.rawValue,
            cancelReason: cancelReason?.rawValue
        ) {
            onAutoStartedRecordingWillEnd?()
        }
        activeRecordingWasAutoStarted = false
    }
}
