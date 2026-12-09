import XCTest
@testable import TranscriptedCore

/// Promise: a long system-audio silence shows the silent warning, a
/// recovery that marks audio healthy mid-silence is flagged silent again on
/// the next quiet buffer, and sound returning clears the warning, exactly as
/// before the per-buffer main-queue hop was latched.
@available(macOS 14.0, *)
final class SystemAudioSilenceLatchTests: XCTestCase {
    private func makeAudio() -> Audio {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SystemAudioSilenceLatchTests-\(UUID().uuidString)", isDirectory: true)
        return Audio(paths: CoreStoragePaths(
            transcripts: root.appendingPathComponent("captures/meetings", isDirectory: true),
            speakerDB: root.appendingPathComponent("state/speakers.sqlite"),
            statsDB: root.appendingPathComponent("state/stats.sqlite"),
            failedQueue: root.appendingPathComponent("state/failed_transcriptions.json"),
            speakerClips: root.appendingPathComponent("tmp/recordings/speaker_clips", isDirectory: true),
            audioCaptures: root.appendingPathComponent("tmp/recordings", isDirectory: true),
            logs: root.appendingPathComponent("logs", isDirectory: true)
        ))
    }

    private func drainMain() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 5)
    }

    func testSilenceWarnsOnceAndRecoveriesAreReflagged() {
        let audio = makeAudio()
        audio.systemAudioStatus = .healthy
        // Pretend the silence began well past the warning threshold.
        audio.systemAudioSilenceStart = Date(timeIntervalSinceNow: -(audio.systemAudioSilenceThreshold + 5))
        XCTAssertFalse(audio.systemAudioSilenceReported)

        audio.updateSystemAudioSilenceTracking(peakLevel: 0)
        drainMain()
        XCTAssertEqual(audio.systemAudioStatus, .silent)
        XCTAssertTrue(audio.systemAudioSilenceReported)

        audio.updateSystemAudioSilenceTracking(peakLevel: 0)
        drainMain()
        XCTAssertEqual(audio.systemAudioStatus, .silent)

        // Something else marks audio healthy mid-silence: the next quiet
        // buffer flags it silent again.
        audio.systemAudioStatus = .healthy
        XCTAssertFalse(audio.systemAudioSilenceReported)
        audio.updateSystemAudioSilenceTracking(peakLevel: 0)
        drainMain()
        XCTAssertEqual(audio.systemAudioStatus, .silent)

        // Sound returns: healthy, and the next silence starts unreported.
        audio.updateSystemAudioSilenceTracking(peakLevel: 0.5)
        drainMain()
        XCTAssertEqual(audio.systemAudioStatus, .healthy)
        XCTAssertNil(audio.systemAudioSilenceStart)
        XCTAssertFalse(audio.systemAudioSilenceReported)
    }

    func testAFailedCaptureIsNeverRelabelledSilent() {
        let audio = makeAudio()
        audio.systemAudioStatus = .failed
        audio.systemAudioSilenceStart = Date(timeIntervalSinceNow: -(audio.systemAudioSilenceThreshold + 5))
        audio.updateSystemAudioSilenceTracking(peakLevel: 0)
        drainMain()
        XCTAssertEqual(audio.systemAudioStatus, .failed)
        XCTAssertFalse(audio.systemAudioSilenceReported)
    }
}
