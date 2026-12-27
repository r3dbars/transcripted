import XCTest
@testable import TranscriptedCore

/// When the start deadline fires with the mic still silent, a meeting that is
/// already capturing call audio is kept. Nothing else is.
final class MeetingStartMicFallbackPolicyTests: XCTestCase {

    private func admits(
        isRecording: Bool = true,
        micStreaming: Bool = false,
        systemStreaming: Bool = true,
        requiresSystemAudio: Bool = true,
        usesPinnedMicrophone: Bool = false
    ) -> Bool {
        MeetingStartMicFallbackPolicy.shouldAdmitSystemAudioFirst(
            isRecording: isRecording,
            micStreaming: micStreaming,
            systemStreaming: systemStreaming,
            requiresSystemAudio: requiresSystemAudio,
            usesPinnedMicrophone: usesPinnedMicrophone
        )
    }

    func testKeepsTheMeetingWhenOnlyTheMicIsMissing() {
        XCTAssertTrue(admits(), "running call audio must not be torn down because the mic is late")
    }

    func testStillFailsAStartWithNothingToKeep() {
        XCTAssertFalse(admits(isRecording: false), "a graph that never started is a real start failure")
        XCTAssertFalse(admits(systemStreaming: false), "no call audio means there is nothing to keep")
        XCTAssertFalse(admits(requiresSystemAudio: false), "a mic-only recording without its mic is empty")
        XCTAssertFalse(admits(micStreaming: true), "a ready mic does not need this")
        XCTAssertFalse(admits(usesPinnedMicrophone: true), "a late pinned mic would land early against the call")
    }
}
