import Foundation
import AVFoundation
import XCTest
@testable import TranscriptedCore

/// Promise: a mic writer that keeps failing does not end the meeting while a
/// fresh segment or the saved system audio can still keep it. The first
/// spent streaks reopen the mic on a new segment; after that the meeting goes
/// on when system audio is being saved, and only a recording with nothing
/// else being saved stops. Every outcome keeps the failure's code for the
/// stop telemetry.
///
/// Synthetic only: the reopen goes through the write-path recovery seam, so
/// no engine or `inputNode` is built and nothing here proves a Bluetooth
/// headset as the default input.
final class MicWriteFailureCapTests: XCTestCase {
    private struct WriteFailure: Error {}

    // MARK: - Policy

    func testASpentStreakReopensTheMicWhileReopensRemain() {
        XCTAssertEqual(
            MicWriteFailureCapPolicy.decision(
                reopensUsed: 0,
                canReopenOnNewSegment: true,
                systemAudioIsBeingSaved: false
            ),
            .reopenOnNewSegment,
            "a mic-only meeting gets a fresh segment before it is ended"
        )
    }

    func testSpentReopensKeepTheMeetingWhenSystemAudioIsSaved() {
        XCTAssertEqual(
            MicWriteFailureCapPolicy.decision(
                reopensUsed: MicWriteFailureCapPolicy.maxSegmentReopens,
                canReopenOnNewSegment: true,
                systemAudioIsBeingSaved: true
            ),
            .keepRecordingWithoutMic
        )
    }

    func testSpentReopensWithNothingElseSavedStopTheRecording() {
        XCTAssertEqual(
            MicWriteFailureCapPolicy.decision(
                reopensUsed: MicWriteFailureCapPolicy.maxSegmentReopens,
                canReopenOnNewSegment: true,
                systemAudioIsBeingSaved: false
            ),
            .stopRecording
        )
    }

    func testAMicThatCannotReopenFallsBackToSystemAudio() {
        // The pinned recorder keeps one writer, so it can't get a new segment.
        XCTAssertEqual(
            MicWriteFailureCapPolicy.decision(
                reopensUsed: 0,
                canReopenOnNewSegment: false,
                systemAudioIsBeingSaved: true
            ),
            .keepRecordingWithoutMic
        )
        XCTAssertEqual(
            MicWriteFailureCapPolicy.decision(
                reopensUsed: 0,
                canReopenOnNewSegment: false,
                systemAudioIsBeingSaved: false
            ),
            .stopRecording
        )
    }

    func testFailureCodesAreShortTelemetrySafeCategories() {
        XCTAssertEqual(
            MicWriteFailureStatus.code(for: NSError(domain: NSOSStatusErrorDomain, code: -50)),
            "osstatus_neg50"
        )
        XCTAssertEqual(
            MicWriteFailureStatus.code(for: NSError(domain: NSPOSIXErrorDomain, code: 28)),
            "posix_28"
        )
        XCTAssertEqual(
            MicWriteFailureStatus.code(for: NSError(domain: NSCocoaErrorDomain, code: 640)),
            "cocoa_640"
        )
        let custom = MicWriteFailureStatus.code(
            for: NSError(domain: "/Users/someone/private", code: 3, userInfo: [NSLocalizedDescriptionKey: "secret text"])
        )
        XCTAssertEqual(custom, "other_3", "an unknown domain never leaks its name or message")
    }

    // MARK: - Through Audio

    func testASpentWriteStreakReopensTheMicAndKeepsRecording() throws {
        let audio = try makeRecordingAudioWithMicFile()
        let reopened = LockedGenerations()
        audio.micFormatRecoveryHandlerForTesting = { reopened.append($0) }

        failUntilCap(audio, error: NSError(domain: NSOSStatusErrorDomain, code: -36))
        settleMainQueue()

        XCTAssertEqual(reopened.value, [audio.recordingSessionGeneration], "one reopen on a new segment")
        XCTAssertTrue(audio.isRecording, "a dead writer must not end the meeting")
        XCTAssertNil(audio.internalStopCause)
        XCTAssertNil(audio.error)
        let snapshot = audio.createPipelineDiagnosticsSnapshot()
        XCTAssertEqual(snapshot.micWriteReopenCount, 1)
        XCTAssertEqual(snapshot.micWriteStatus, "osstatus_neg36")
        XCTAssertEqual(snapshot.privacySafeContext["mic_write_status"], "osstatus_neg36")
    }

    func testAWriterThatKeepsFailingWithSystemAudioSavedKeepsTheMeeting() throws {
        let audio = try makeRecordingAudioWithMicFile()
        audio.systemAudioStreaming = true
        let reopened = LockedGenerations()
        audio.micFormatRecoveryHandlerForTesting = { generation in
            reopened.append(generation)
            // Stand-in for the recovery clearing the streak on a new segment.
            audio.recordMicWriteSuccess(generation: generation)
        }

        for _ in 0...MicWriteFailureCapPolicy.maxSegmentReopens {
            failUntilCap(audio, error: WriteFailure())
            settleMainQueue()
        }

        XCTAssertEqual(reopened.value.count, MicWriteFailureCapPolicy.maxSegmentReopens, "reopens are bounded")
        XCTAssertTrue(audio.isRecording, "system audio is still being saved, so the meeting goes on")
        XCTAssertNil(audio.internalStopCause)
        XCTAssertNil(audio.error)
    }

    func testAWriterThatKeepsFailingWithNothingElseSavedStops() throws {
        let audio = try makeRecordingAudioWithMicFile()
        audio.systemAudioFailed = true
        audio.micFormatRecoveryHandlerForTesting = { generation in
            audio.recordMicWriteSuccess(generation: generation)
        }
        let completed = expectation(description: "recording stopped")
        audio.onRecordingComplete = { _, _ in completed.fulfill() }

        for _ in 0...MicWriteFailureCapPolicy.maxSegmentReopens {
            failUntilCap(audio, error: NSError(domain: NSPOSIXErrorDomain, code: 5))
            settleMainQueue()
        }
        wait(for: [completed], timeout: 15)

        XCTAssertFalse(audio.isRecording)
        XCTAssertEqual(audio.internalStopCause, .micWriteFailed)
        XCTAssertNotNil(audio.error)
        XCTAssertEqual(audio.createPipelineDiagnosticsSnapshot().micWriteStatus, "posix_5", "the stop names what failed")
    }

    func testANewRecordingStartsWithCleanWriteHealth() throws {
        let audio = try makeRecordingAudioWithMicFile()
        audio.micFormatRecoveryHandlerForTesting = { _ in }
        failUntilCap(audio, error: WriteFailure())
        settleMainQueue()
        XCTAssertNotEqual(audio.createPipelineDiagnosticsSnapshot().micWriteStatus, MicWriteFailureStatus.none)

        audio.prepareForNewRecordingStart()

        let snapshot = audio.createPipelineDiagnosticsSnapshot()
        XCTAssertEqual(snapshot.micWriteStatus, MicWriteFailureStatus.none)
        XCTAssertEqual(snapshot.micWriteReopenCount, 0)
    }

    // MARK: - Harness

    private func failUntilCap(_ audio: Audio, error: Error) {
        for _ in 0..<audio.maxConsecutiveWriteErrors {
            audio.recordMicWriteFailure(error)
        }
    }

    private func makeRecordingAudioWithMicFile() throws -> Audio {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MicWriteFailureCapTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let audio = Audio(paths: CoreStoragePaths(
            transcripts: root.appendingPathComponent("captures/meetings", isDirectory: true),
            speakerDB: root.appendingPathComponent("state/speakers.sqlite"),
            statsDB: root.appendingPathComponent("state/stats.sqlite"),
            failedQueue: root.appendingPathComponent("state/failed_transcriptions.json"),
            speakerClips: root.appendingPathComponent("tmp/recordings/speaker_clips", isDirectory: true),
            audioCaptures: root.appendingPathComponent("tmp/recordings", isDirectory: true),
            logs: root.appendingPathComponent("logs", isDirectory: true)
        ))
        audio.prepareForNewRecordingStart()
        audio.isRecording = true

        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let url = audio.paths.audioCaptures.appendingPathComponent("mic-\(UUID().uuidString).wav")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let writer = try AVAudioFile(
            forWriting: url,
            settings: format.settings,
            commonFormat: format.commonFormat,
            interleaved: format.isInterleaved
        )
        XCTAssertTrue(
            audio.micAudioFileOwnership.installSessionWriter(writer, generation: audio.recordingSessionGeneration).didInstall
        )
        return audio
    }

    private func settleMainQueue() {
        let settled = expectation(description: "main queue settled")
        DispatchQueue.main.async { settled.fulfill() }
        wait(for: [settled], timeout: 5)
    }

    private final class LockedGenerations: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [UInt64] = []

        var value: [UInt64] {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }

        func append(_ generation: UInt64) {
            lock.lock()
            stored.append(generation)
            lock.unlock()
        }
    }
}
