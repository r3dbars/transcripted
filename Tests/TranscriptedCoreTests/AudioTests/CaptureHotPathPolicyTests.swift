import AVFoundation
import XCTest
@testable import TranscriptedCore

/// Promises behind the capture and decode savings:
/// - the 2 ms startup poll stops after 250 ms without a first buffer;
/// - only buffers the pinned recorder owns skip the defensive copy;
/// - a decode reserves a little headroom past an estimated length, so a
///   compressed file a few frames longer than its estimate never doubles the
///   whole-meeting array;
/// - a cancelled diarization run stops between slices.
final class CaptureHotPathPolicyTests: XCTestCase {
    func testStartupPollEndsAfterAQuarterSecondWithoutAudio() {
        XCTAssertFalse(PinnedMicrophoneCapture.startupPollExpired(since: 100, now: 100))
        XCTAssertFalse(PinnedMicrophoneCapture.startupPollExpired(since: 100, now: 100.249))
        XCTAssertTrue(PinnedMicrophoneCapture.startupPollExpired(since: 100, now: 100.25))
        XCTAssertTrue(PinnedMicrophoneCapture.startupPollExpired(since: 100, now: 130))
    }

    func testOnlyPinnedRecorderBuffersSkipTheDefensiveCopy() {
        XCTAssertTrue(MicCaptureTiming.redactedBeforeConversion(rawPeak: 0.2).deliversOwnedBuffer)
        XCTAssertFalse(MicCaptureTiming.native(hostSeconds: 1, received: 1).deliversOwnedBuffer)
    }

    func testDecodeReservationKeepsHeadroomPastTheEstimate() {
        XCTAssertEqual(AudioResampler.reservedSampleCount(forEstimatedFrames: 0), 0)
        XCTAssertEqual(AudioResampler.reservedSampleCount(forEstimatedFrames: -5), 0)
        XCTAssertEqual(AudioResampler.reservedSampleCount(forEstimatedFrames: 1), 4_097)
        // One hour at 16 kHz: 1% headroom, far below the doubling it avoids.
        let hour = 16_000 * 3_600
        XCTAssertEqual(AudioResampler.reservedSampleCount(forEstimatedFrames: hour), hour + hour / 100)
    }

    func testCancelledDiarizationRunThrowsCancellation() {
        let cancellation = NemotronRunCancellation()
        XCTAssertFalse(cancellation.isCancelled)
        XCTAssertNoThrow(try cancellation.check())
        cancellation.cancel()
        XCTAssertTrue(cancellation.isCancelled)
        XCTAssertThrowsError(try cancellation.check()) { XCTAssertTrue($0 is CancellationError) }
    }
}
