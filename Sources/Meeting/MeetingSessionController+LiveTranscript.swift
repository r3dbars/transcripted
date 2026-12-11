import Foundation
import TranscriptedCore

@available(macOS 14.0, *)
extension MeetingSessionController {
    /// Hands the live transcript service this recording's capture, once per
    /// recording identity. The saved meeting pipeline is unaffected.
    func beginLiveTranscriptCaptureIfNeeded() {
        guard let identity = activeRecordingIdentity,
              LiveMeetingTranscriptService.shared.sessionID != identity else { return }
        LiveMeetingTranscriptService.shared.beginCapture(
            sessionID: identity, router: sttRouter,
            capturesSystemAudio: capture.currentRecordingCapturesSystemAudio,
            deliveryEnabled: { [weak capture = capture] enabled, epoch in capture?.setLivePCMDeliveryEnabled(enabled, previewEpoch: epoch) },
            // A dictation gets the Neural Engine to itself; the island's live
            // transcript queues its audio and catches up after.
            shouldCaptionsYield: { [weak router = sttRouter] in
                guard let router else { return false }
                return router.isRecording || router.isTranscribing
            }
        )
    }
}
