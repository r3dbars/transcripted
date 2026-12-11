import XCTest
import AVFoundation
@testable import TranscriptedCore

/// Lock-owned generation and callback counts shared with the capture queue.
private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: UInt64

    init(_ value: UInt64) { stored = value }

    var value: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func advance() {
        lock.lock()
        stored += 1
        lock.unlock()
    }
}

/// Host-side pin for the recording-end tail handoff: the last moments of a
/// meeting's system audio must reach the saved WAV when the user presses Stop.
/// `Audio.stop()` has to arm the finishing handoff before the generation
/// advances, finish and drain the capture rather than cancel it, and close the
/// writer behind the drained writes.
final class SystemAudioStopTailHandoffTests: XCTestCase {
    private static let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 48000,
        channels: 2,
        interleaved: false
    )!

    private func makeCapture() -> CoreAudioSystemAudioCapture {
        let format = Self.format
        return CoreAudioSystemAudioCapture(
            hardwareHooks: .init(
                prepare: { format },
                start: {},
                stop: {},
                currentFormat: { format }
            ),
            clock: { 100 }
        )
    }

    private func makeBuffer(marker: Float) -> AVAudioPCMBuffer {
        let result = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: 8)!
        result.frameLength = 8
        for item in UnsafeMutableAudioBufferListPointer(result.mutableAudioBufferList) {
            memset(item.mData!, 0, Int(item.mDataByteSize))
        }
        result.floatChannelData![0][0] = marker
        result.floatChannelData![1][0] = -marker
        return result
    }

    private func timingStamp(host: UInt64, sample: Double) -> AudioTimeStamp {
        var stamp = AudioTimeStamp()
        stamp.mHostTime = host
        stamp.mSampleTime = sample
        stamp.mFlags = [.hostTimeValid, .sampleTimeValid]
        return stamp
    }

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    /// Run the real `Audio.stop()` and deliver
    /// one buffer at the exact instant the generation advances (the earliest
    /// a stale buffer can arrive), with a second still queued in the ring for
    /// the backend stop to drain. Both must be saved: the first needs the
    /// finishing handoff armed before the bump, the second needs stop to
    /// finish and drain the capture rather than cancel it.
    func testRealStopSavesBuffersFromTheGenerationBumpAndTheDrainedRing() throws {
        let directory = try makeTemporaryDirectory()
        let audio = Audio(paths: CoreStoragePaths(
            transcripts: directory.appendingPathComponent("captures/meetings", isDirectory: true),
            speakerDB: directory.appendingPathComponent("state/speakers.sqlite"),
            statsDB: directory.appendingPathComponent("state/stats.sqlite"),
            failedQueue: directory.appendingPathComponent("state/failed_transcriptions.json"),
            speakerClips: directory.appendingPathComponent("tmp/recordings/speaker_clips", isDirectory: true),
            audioCaptures: directory.appendingPathComponent("tmp/recordings", isDirectory: true),
            logs: directory.appendingPathComponent("logs", isDirectory: true)
        ))
        audio.prepareForNewRecordingStart()
        let generation = audio.recordingSessionGeneration

        let capture = makeCapture()
        let attempt = SystemAudioCaptureStartAttempt(capture: capture)
        let url = directory.appendingPathComponent("system.wav")
        let writer = try AVAudioFile(forWriting: url, settings: Self.format.settings)
        audio.systemAudioFileQueue.sync {
            attempt.writeTimeline.install(writer: writer, generation: generation)
            _ = audio.systemAudioCaptureAttemptOwnership.begin(
                generation: generation,
                capture: attempt
            )
            XCTAssertTrue(
                audio.systemAudioCaptureAttemptOwnership.install(
                    writer,
                    generation: generation,
                    capture: attempt,
                    fileURL: url
                )
            )
        }

        // Mirrors AudioFileManager's production buffer callback.
        let normalDeliveries = LockedCounter(0)
        let finishingDeliveries = LockedCounter(0)
        try attempt.prepare()
        try attempt.startTimedIfNotCancelled { [unowned audio] buffer, timing in
            guard generation == audio.recordingSessionGeneration else {
                finishingDeliveries.advance()
                attempt.enqueueFinishingBuffer(
                    buffer,
                    timing: timing,
                    writer: writer,
                    queue: audio.systemAudioFileQueue
                ) { error in
                    XCTFail("Tail write failed: \(error)")
                }
                return
            }
            normalDeliveries.advance()
        }

        let advances = LockedCounter(0)
        audio.afterRecordingSessionGenerationAdvanceForTesting = { _ in
            advances.advance()
            capture.receiveForTesting(self.makeBuffer(marker: 0.25), timestamp: self.timingStamp(host: 1_000, sample: 0))
            capture.drainForTesting()
            // Left in the ring for the backend stop to drain.
            capture.receiveForTesting(self.makeBuffer(marker: 0.5), timestamp: self.timingStamp(host: 2_000, sample: 8))
        }
        defer { audio.afterRecordingSessionGenerationAdvanceForTesting = nil }

        let completed = expectation(description: "recording finalized")
        audio.onRecordingCompleteWithTimeline = { stopGeneration, _, systemURL, _, timeline in
            XCTAssertNotEqual(stopGeneration, generation, "stop advances its own lifecycle generation")
            XCTAssertEqual(systemURL, url, "coordinates belong to the exact finalized system artifact")
            XCTAssertEqual(timeline?.identity.generation, generation, "timeline keeps the capture generation")
            XCTAssertEqual(timeline?.map(startHostTime: 1_000, endHostTime: 2_000).first?.end, 8.0 / 48_000)
            XCTAssertEqual(timeline?.unmappedFrameCount, 8, "the final unbounded buffer is withheld")
            completed.fulfill()
        }
        audio.stop()
        audio.afterRecordingSessionGenerationAdvanceForTesting = nil
        XCTAssertEqual(advances.value, 1, "stop() must advance the generation exactly once")
        wait(for: [completed], timeout: 5)

        let savedFile = try AVAudioFile(forReading: url)
        XCTAssertEqual(savedFile.length, 16, "Both tail buffers must reach the WAV before the writer closes")
        XCTAssertEqual(normalDeliveries.value, 0, "The normal-write path must not satisfy this tail test")
        XCTAssertEqual(finishingDeliveries.value, 2)
        let savedPCM = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: savedFile.processingFormat, frameCapacity: 16))
        try savedFile.read(into: savedPCM)
        guard savedPCM.frameLength == 16 else {
            return XCTFail("Expected 16 saved frames before inspecting tail markers")
        }
        let channels = try XCTUnwrap(savedPCM.floatChannelData)
        XCTAssertEqual(channels[0][0], 0.25, accuracy: 0.0001)
        XCTAssertEqual(channels[0][8], 0.5, accuracy: 0.0001)
        XCTAssertFalse(attempt.hasFinalizationFailure)
    }
}
