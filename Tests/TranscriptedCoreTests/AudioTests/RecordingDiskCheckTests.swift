import XCTest
@testable import TranscriptedCore

/// The ~30 s free-space check keeps watching every recording, even after an
/// earlier recording's stat hung forever on a dead volume. Within one
/// recording only one stat runs at a time, so a hung volume can't pile up
/// blocked threads.
///
/// The volumes here are fakes handed to the check: one that never answers
/// and one that reports a number. No engine or input node is built, so this
/// says nothing about a Bluetooth headset as the default input or about a
/// real disk filling up.
final class RecordingDiskCheckTests: XCTestCase {

    private func makeRecordingAudio() throws -> Audio {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecordingDiskCheckTests-\(UUID().uuidString)", isDirectory: true)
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
        return audio
    }

    /// Starts the next recording on the same `Audio`, the way a host does
    /// after the last one ended.
    private func startNextRecording(on audio: Audio) {
        audio.isRecording = false
        audio.prepareForNewRecordingStart()
        audio.isRecording = true
    }

    /// A volume whose stat never returns until the test ends. Teardown lets
    /// the blocked utility thread go so it doesn't outlive the test.
    private func hungVolume(_ reached: XCTestExpectation) -> @Sendable (String) -> Int64? {
        let release = DispatchSemaphore(value: 0)
        addTeardownBlock { release.signal() }
        return { _ in
            reached.fulfill()
            release.wait()
            return nil
        }
    }

    /// Lets main-queue work already scheduled by the code under test run.
    private func settleMainQueue() {
        let settled = expectation(description: "main queue settled")
        DispatchQueue.main.async { settled.fulfill() }
        wait(for: [settled], timeout: 5)
    }

    func testAStatHungInAnEarlierRecordingDoesNotTurnOffTheNextRecordingsChecks() throws {
        let audio = try makeRecordingAudio()
        let firstReached = expectation(description: "first recording's stat started")
        XCTAssertTrue(audio.checkFreeDiskSpaceOffMain(readFreeSpace: hungVolume(firstReached)))
        wait(for: [firstReached], timeout: 15)

        startNextRecording(on: audio)
        let completed = expectation(description: "low-disk stop finished")
        audio.onRecordingComplete = { _, _ in completed.fulfill() }
        let started = audio.checkFreeDiskSpaceOffMain { _ in 10_000_000 }

        XCTAssertTrue(started, "the new recording must get its own disk check")
        guard started else { return }
        wait(for: [completed], timeout: 15)
        XCTAssertFalse(audio.isRecording, "10 MB free must stop the new recording")
        XCTAssertEqual(audio.internalStopCause, .diskLow)
    }

    func testOneRecordingRunsOnlyOneStatAtATime() throws {
        let audio = try makeRecordingAudio()
        let reached = expectation(description: "stat started")
        XCTAssertTrue(audio.checkFreeDiskSpaceOffMain(readFreeSpace: hungVolume(reached)))
        wait(for: [reached], timeout: 15)

        XCTAssertFalse(
            audio.checkFreeDiskSpaceOffMain { _ in
                XCTFail("a second stat must not start while the first is stuck")
                return nil
            },
            "a hung stat keeps later checks in the same recording off"
        )
    }

    func testAnEarlierRecordingsStatFinishingLateDoesNotReopenTheCurrentOne() throws {
        let audio = try makeRecordingAudio()
        let firstReached = expectation(description: "first recording's stat started")
        let firstReturned = expectation(description: "first recording's stat returned")
        let releaseFirst = DispatchSemaphore(value: 0)
        addTeardownBlock { releaseFirst.signal() }
        XCTAssertTrue(audio.checkFreeDiskSpaceOffMain { _ in
            firstReached.fulfill()
            releaseFirst.wait()
            firstReturned.fulfill()
            return 500_000_000
        })
        wait(for: [firstReached], timeout: 15)

        startNextRecording(on: audio)
        let secondReached = expectation(description: "second recording's stat started")
        XCTAssertTrue(audio.checkFreeDiskSpaceOffMain(readFreeSpace: hungVolume(secondReached)))
        wait(for: [secondReached], timeout: 15)

        releaseFirst.signal()
        wait(for: [firstReturned], timeout: 15)
        settleMainQueue()

        XCTAssertFalse(
            audio.checkFreeDiskSpaceOffMain { _ in
                XCTFail("the current recording's stat is still stuck")
                return nil
            },
            "the old stat finishing must not free the current recording's slot"
        )
    }
}
