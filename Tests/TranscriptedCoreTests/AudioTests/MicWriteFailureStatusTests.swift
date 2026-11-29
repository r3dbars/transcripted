import Foundation
import XCTest
@testable import TranscriptedCore

/// Promise: when ten mic writes in a row fail and the meeting stops
/// (`stop_cause=mic_write_failed`), the stop telemetry names the failure that
/// hit the cap as a short code (`mic_write_status`). A streak that a later
/// write cleared names nothing, and a new start (even one that fails
/// preflight) never carries the previous meeting's code. The stop itself is
/// unchanged: the cap still ends the recording.
///
/// Synthetic only: failures are fed straight to the write-failure counter,
/// so no engine, `inputNode` or audio device is touched and nothing here
/// says anything about a Bluetooth headset as the default input.
final class MicWriteFailureStatusTests: XCTestCase {
    private struct WriteFailure: Error {}

    // MARK: - The code

    func testFailureCodesNameTheErrorFamilyAndNumberOnly() {
        XCTAssertEqual(
            MicWriteFailureStatus.code(for: NSError(domain: NSOSStatusErrorDomain, code: -36)),
            "osstatus_neg36"
        )
        XCTAssertEqual(
            MicWriteFailureStatus.code(for: NSError(domain: NSPOSIXErrorDomain, code: 5)),
            "posix_5"
        )
        XCTAssertEqual(
            MicWriteFailureStatus.code(for: NSError(domain: NSCocoaErrorDomain, code: 640)),
            "cocoa_640"
        )
        let custom = MicWriteFailureStatus.code(for: NSError(
            domain: "/Users/someone/Private Meeting.wav",
            code: 3,
            userInfo: [NSLocalizedDescriptionKey: "secret words"]
        ))
        XCTAssertEqual(custom, "other_3", "an unknown domain never leaks its name or message")
    }

    func testTheMostNegativeCodeDoesNotTrap() {
        XCTAssertEqual(
            MicWriteFailureStatus.code(for: NSError(domain: NSOSStatusErrorDomain, code: Int.min)),
            "osstatus_neg9223372036854775808"
        )
    }

    func testEveryCodeIsATelemetrySafeCategory() throws {
        // Same shape the off-device sanitizers keep for categorical values.
        let category = try NSRegularExpression(pattern: "^[a-z0-9][a-z0-9_]*$")
        let dropped = ["audio", "error", "file", "name", "path", "text", "title", "token", "url", "speaker"]
        let errors: [Error] = [
            NSError(domain: NSOSStatusErrorDomain, code: Int.min),
            NSError(domain: NSPOSIXErrorDomain, code: Int.max),
            NSError(domain: NSCocoaErrorDomain, code: 0),
            NSError(domain: "Some.Domain With Spaces", code: -1),
            WriteFailure(),
        ]
        let values = errors.map(MicWriteFailureStatus.code(for:)) + [MicWriteFailureStatus.none]
        for value in values {
            XCTAssertLessThanOrEqual(value.count, 80, value)
            XCTAssertNotNil(
                category.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
                "\(value) must be a lowercase category"
            )
            for fragment in dropped {
                XCTAssertFalse(value.contains(fragment), "\(value) contains \(fragment)")
            }
        }
    }

    // MARK: - Through Audio

    func testTheFailureThatHitsTheCapNamesTheStop() throws {
        let audio = try makeRecordingAudio()
        let completed = expectation(description: "recording stopped")
        audio.onRecordingComplete = { _, _ in completed.fulfill() }

        for _ in 1..<audio.maxConsecutiveWriteErrors {
            XCTAssertFalse(audio.recordMicWriteFailure(NSError(domain: NSPOSIXErrorDomain, code: 5)))
        }
        XCTAssertEqual(
            audio.createPipelineDiagnosticsSnapshot().micWriteStatus,
            MicWriteFailureStatus.none,
            "a streak below the cap hasn't stopped anything yet"
        )
        XCTAssertTrue(audio.recordMicWriteFailure(NSError(domain: NSOSStatusErrorDomain, code: -36)))
        wait(for: [completed], timeout: 15)

        XCTAssertFalse(audio.isRecording, "the cap still ends the recording")
        XCTAssertEqual(audio.internalStopCause, .micWriteFailed)
        let snapshot = audio.createPipelineDiagnosticsSnapshot()
        XCTAssertEqual(snapshot.micWriteStatus, "osstatus_neg36", "the failure that hit the cap names the stop")
        XCTAssertEqual(snapshot.privacySafeContext["mic_write_status"], "osstatus_neg36")
    }

    func testAStreakThatALaterWriteClearedNamesNothing() throws {
        let audio = try makeRecordingAudio()
        let generation = audio.recordingSessionGeneration

        for _ in 1..<audio.maxConsecutiveWriteErrors {
            audio.recordMicWriteFailure(NSError(domain: NSPOSIXErrorDomain, code: 5))
        }
        audio.recordMicWriteSuccess(generation: generation)
        for _ in 1..<audio.maxConsecutiveWriteErrors {
            audio.recordMicWriteFailure(NSError(domain: NSPOSIXErrorDomain, code: 28))
        }
        settleMainQueue()

        XCTAssertTrue(audio.isRecording, "no streak reached the cap")
        XCTAssertNil(audio.internalStopCause)
        let snapshot = audio.createPipelineDiagnosticsSnapshot()
        XCTAssertEqual(snapshot.micWriteStatus, MicWriteFailureStatus.none)
        XCTAssertEqual(snapshot.privacySafeContext["mic_write_status"], MicWriteFailureStatus.none)
    }

    func testANewRecordingStartsWithNoStatus() throws {
        let audio = try makeRecordingAudio()
        let completed = expectation(description: "recording stopped")
        audio.onRecordingComplete = { _, _ in completed.fulfill() }
        hitTheCap(on: audio, with: NSError(domain: NSPOSIXErrorDomain, code: 5))
        wait(for: [completed], timeout: 15)
        XCTAssertEqual(audio.createPipelineDiagnosticsSnapshot().micWriteStatus, "posix_5")

        audio.prepareForNewRecordingStart()

        XCTAssertEqual(audio.createPipelineDiagnosticsSnapshot().micWriteStatus, MicWriteFailureStatus.none)
    }

    func testAStartThatFailsPreflightCarriesNoPreviousStatus() throws {
        // The save folder sits under a regular file, so preflight can't write
        // its probe and refuses before any device or permission check.
        let audio = try makeRecordingAudio(unwritableSaveFolder: true)
        guard RecordingValidator.resolvedSaveDirectory(paths: audio.paths) == audio.paths.transcripts else {
            throw XCTSkip("a custom save location is set in this process's defaults; preflight could pass")
        }
        let completed = expectation(description: "recording stopped")
        audio.onRecordingComplete = { _, _ in completed.fulfill() }
        hitTheCap(on: audio, with: NSError(domain: NSPOSIXErrorDomain, code: 5))
        wait(for: [completed], timeout: 15)
        XCTAssertEqual(audio.createPipelineDiagnosticsSnapshot().micWriteStatus, "posix_5")
        let stopMessage = audio.error

        audio.start()
        let preflightFailed = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in !audio.isStarting && audio.error != stopMessage },
            object: nil
        )
        wait(for: [preflightFailed], timeout: 15)

        XCTAssertFalse(audio.isRecording, "preflight refused the start")
        XCTAssertEqual(
            audio.createPipelineDiagnosticsSnapshot().micWriteStatus,
            MicWriteFailureStatus.none,
            "meeting_recording_start_failed must not report the last meeting's write failure"
        )
    }

    // MARK: - Harness

    private func hitTheCap(on audio: Audio, with error: Error) {
        for _ in 0..<audio.maxConsecutiveWriteErrors {
            audio.recordMicWriteFailure(error)
        }
    }

    private func makeRecordingAudio(unwritableSaveFolder: Bool = false) throws -> Audio {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MicWriteFailureStatusTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        var transcripts = root.appendingPathComponent("captures/meetings", isDirectory: true)
        if unwritableSaveFolder {
            let blocker = root.appendingPathComponent("captures")
            try Data("not a folder".utf8).write(to: blocker)
            transcripts = blocker.appendingPathComponent("meetings", isDirectory: true)
        }
        let audio = Audio(paths: CoreStoragePaths(
            transcripts: transcripts,
            speakerDB: root.appendingPathComponent("state/speakers.sqlite"),
            statsDB: root.appendingPathComponent("state/stats.sqlite"),
            failedQueue: root.appendingPathComponent("state/failed_transcriptions.json"),
            speakerClips: root.appendingPathComponent("tmp/recordings/speaker_clips", isDirectory: true),
            audioCaptures: root.appendingPathComponent("tmp/recordings", isDirectory: true),
            logs: root.appendingPathComponent("logs", isDirectory: true)
        ))
        audio.prepareForNewRecordingStart()
        audio.isRecording = true
        return audio
    }

    private func settleMainQueue() {
        let settled = expectation(description: "main queue settled")
        DispatchQueue.main.async { settled.fulfill() }
        wait(for: [settled], timeout: 5)
    }
}
