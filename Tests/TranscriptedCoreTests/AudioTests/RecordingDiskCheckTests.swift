import XCTest
@testable import TranscriptedCore

/// The ~30 s free-space check keeps watching every recording, even after an
/// earlier recording's stat hung on a dead volume. Within one recording only
/// one stat runs at a time, and a stale stat finishing late never frees a newer
/// recording's slot or stops a newer recording. No engine or input node is built.
final class RecordingDiskCheckTests: XCTestCase {

    private func makeRecordingAudio() throws -> Audio {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecordingDiskCheckTests-\(UUID().uuidString)", isDirectory: true)
        let audioCaptures = root.appendingPathComponent("tmp/recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: audioCaptures, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let audio = Audio(paths: CoreStoragePaths(
            transcripts: root.appendingPathComponent("captures/meetings", isDirectory: true),
            speakerDB: root.appendingPathComponent("state/speakers.sqlite"),
            statsDB: root.appendingPathComponent("state/stats.sqlite"),
            failedQueue: root.appendingPathComponent("state/failed_transcriptions.json"),
            speakerClips: root.appendingPathComponent("tmp/recordings/speaker_clips", isDirectory: true),
            audioCaptures: audioCaptures,
            logs: root.appendingPathComponent("logs", isDirectory: true)
        ))
        audio.prepareForNewRecordingStart()
        audio.isRecording = true
        return audio
    }

    private func startNextRecording(on audio: Audio) {
        audio.isRecording = false
        audio.prepareForNewRecordingStart()
        audio.isRecording = true
    }

    private func settleMainQueue() {
        let settled = expectation(description: "main queue settled")
        DispatchQueue.main.async { settled.fulfill() }
        wait(for: [settled], timeout: 5)
    }

    private func waitForDiskCheckSlotToClear(on audio: Audio) {
        let cleared = expectation(description: "disk check slot cleared")
        func poll() {
            if audio.diskSpaceCheckInFlightGeneration == nil {
                cleared.fulfill()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.005, execute: poll)
            }
        }
        DispatchQueue.main.async(execute: poll)
        wait(for: [cleared], timeout: 10)
    }

    func testAStatHungInAnEarlierRecordingDoesNotTurnOffTheNextRecordingsChecks() throws {
        let audio = try makeRecordingAudio()
        let firstGeneration = audio.recordingSessionGeneration
        audio.diskSpaceCheckInFlightGeneration = firstGeneration

        startNextRecording(on: audio)
        let secondGeneration = audio.recordingSessionGeneration
        XCTAssertNotEqual(secondGeneration, firstGeneration)

        audio.checkFreeDiskSpaceOffMain()
        XCTAssertEqual(
            audio.diskSpaceCheckInFlightGeneration,
            secondGeneration,
            "the new recording must claim its own disk-check slot despite the earlier hung stat"
        )
        waitForDiskCheckSlotToClear(on: audio)

        let completed = expectation(description: "low-disk stop finished")
        audio.onRecordingComplete = { _, _ in completed.fulfill() }
        audio.reactToFreeDiskSpace(10_000_000)

        wait(for: [completed], timeout: 10)
        XCTAssertFalse(audio.isRecording, "10 MB free must stop the new recording")
        XCTAssertEqual(audio.internalStopCause, .diskLow)
    }

    func testOneRecordingRunsOnlyOneStatAtATime() throws {
        let audio = try makeRecordingAudio()
        let generation = audio.recordingSessionGeneration
        audio.diskSpaceCheckInFlightGeneration = generation

        audio.checkFreeDiskSpaceOffMain()
        XCTAssertEqual(audio.diskSpaceCheckInFlightGeneration, generation)

        // Independent round-trip confirms utility + main ran without clearing `audio`'s hung slot.
        let probe = try makeRecordingAudio()
        probe.checkFreeDiskSpaceOffMain()
        waitForDiskCheckSlotToClear(on: probe)
        settleMainQueue()

        XCTAssertEqual(audio.diskSpaceCheckInFlightGeneration, generation)
    }

    func testAnEarlierRecordingsStatFinishingLateDoesNotReopenTheCurrentOne() throws {
        let audio = try makeRecordingAudio()
        let firstGeneration = audio.recordingSessionGeneration
        audio.checkFreeDiskSpaceOffMain()
        XCTAssertEqual(audio.diskSpaceCheckInFlightGeneration, firstGeneration)

        startNextRecording(on: audio)
        let secondGeneration = audio.recordingSessionGeneration
        audio.diskSpaceCheckInFlightGeneration = secondGeneration

        let probe = try makeRecordingAudio()
        probe.checkFreeDiskSpaceOffMain()
        waitForDiskCheckSlotToClear(on: probe)
        settleMainQueue()

        XCTAssertEqual(
            audio.diskSpaceCheckInFlightGeneration,
            secondGeneration,
            "the old stat finishing late must not free the current recording's slot"
        )
    }

    func testLowDiskThresholdWarnsUnder100MBAndIgnoresStaleGenerationStop() throws {
        let audio = try makeRecordingAudio()
        audio.reactToFreeDiskSpace(75_000_000)
        settleMainQueue()
        XCTAssertTrue(audio.isRecording, "75 MB free warns without stopping")
        XCTAssertNil(audio.internalStopCause)
        XCTAssertNil(audio.error)

        audio.reactToFreeDiskSpace(10_000_000)
        startNextRecording(on: audio)
        settleMainQueue()
        XCTAssertTrue(audio.isRecording, "a stale low-disk stop must not stop the next recording")
        XCTAssertNil(audio.internalStopCause)
        XCTAssertNil(audio.error)
    }
}
