import XCTest
import AVFoundation
import CoreAudio
import QuartzCore
@testable import TranscriptedCore

/// Promise: a meeting left recording behind a closed lid waits for the real
/// wake. Dark wakes don't spend the recovery budget that ends a recording.
final class SystemSleepHoldTests: XCTestCase {
    private typealias Display = MacSleepState.Display

    func testClosedLidWithoutAnotherScreenLooksAsleep() {
        XCTAssertTrue(MacSleepState.looksAsleep(displays: [], lidClosed: true))
        XCTAssertTrue(MacSleepState.looksAsleep(
            displays: [Display(isBuiltIn: true, isAsleep: false)], lidClosed: true
        ), "The lid's own screen can't be in use while it is shut")
        XCTAssertTrue(MacSleepState.looksAsleep(
            displays: [Display(isBuiltIn: false, isAsleep: true)], lidClosed: true
        ))
        XCTAssertTrue(MacSleepState.screensAreOff(
            displays: [Display(isBuiltIn: true, isAsleep: true)], lidClosed: false
        ))
        XCTAssertFalse(MacSleepState.looksAsleep(
            displays: [Display(isBuiltIn: true, isAsleep: true)], lidClosed: false
        ), "Lid open with sleeping screens: a missed wake notice must still recover")
    }

    func testMacInUseLooksAwake() {
        XCTAssertFalse(MacSleepState.looksAsleep(
            displays: [Display(isBuiltIn: true, isAsleep: false)], lidClosed: false
        ))
        XCTAssertFalse(MacSleepState.looksAsleep(
            displays: [Display(isBuiltIn: false, isAsleep: false)], lidClosed: true
        ), "Closed lid on an external screen")
        XCTAssertFalse(MacSleepState.looksAsleep(displays: [], lidClosed: false), "Headless Mac")
    }

    func testHoldOnlyEndsPastTheLimitOnAMacInUse() {
        func decision(_ awake: TimeInterval, asleep: Bool) -> SystemSleepHoldPolicy.Decision {
            SystemSleepHoldPolicy.decision(heldFor: awake, limit: 30, macLooksAsleep: { asleep })
        }
        XCTAssertEqual(decision(30, asleep: false), .hold)
        XCTAssertEqual(decision(31, asleep: true), .holdAgain)
        XCTAssertEqual(decision(31, asleep: false), .release)
    }

    func testPinnedMicrophoneWaitsOutDarkWakes() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        var now: TimeInterval = 100, starts = 0, asleep = false
        var failures = 0
        let capture = PinnedMicrophoneCapture(
            deviceID: 1,
            hardwareHooks: .init(
                prepare: { _ in format },
                start: { _ in
                    starts += 1
                    if asleep { throw NSError(domain: "HALTest", code: 1) }
                },
                stop: {},
                currentFormat: { _ in format },
                isAlive: { _ in true }
            ),
            clock: { now },
            macLooksAsleep: { asleep }
        )
        defer { capture.stop() }
        _ = try capture.prepare()
        try capture.start(
            bufferCallback: { _ in },
            eventHandler: { if case .failed = $0 { failures += 1 } }
        )
        XCTAssertEqual(starts, 1)

        capture.prepareForSystemSleep()
        asleep = true
        for _ in 0..<600 { now += 1; capture.drainForTesting() }
        XCTAssertEqual(starts, 1, "Nothing is rebuilt while the lid is shut")
        XCTAssertEqual(failures, 0)

        asleep = false
        capture.recoverAfterSystemWake()
        for _ in 0..<10 { now += 1; capture.drainForTesting() }
        XCTAssertGreaterThan(starts, 1, "A mic that stopped during sleep restarts after the wake")
        XCTAssertEqual(failures, 0)
    }

    /// Promise: the recording's own sleep hold also lasts through dark wakes,
    /// ends on a Mac in use, and never drops a sleep that came in meanwhile.
    func testRecordingHoldFollowsTheMacAndTheNewestSleep() throws {
        let audio = try makeAudio()
        let recording: UInt64 = 7
        audio.markSystemSleepPending(for: recording)
        let slept = CACurrentMediaTime()
        func isPending(_ awake: TimeInterval, asleep: @autoclosure () -> Bool) -> Bool {
            audio.isSystemSleepPending(for: recording, now: slept + awake, macLooksAsleep: asleep)
        }

        XCTAssertTrue(isPending(20, asleep: false), "Inside the limit")
        for awake in stride(from: 40.0, through: 640, by: 40) {
            XCTAssertTrue(isPending(awake, asleep: true), "Dark wakes, \(awake) s in")
        }
        XCTAssertFalse(audio.isSystemSleepPending(for: recording + 1), "Another recording")

        // The lid shuts again while the Mac's screens are being checked.
        func newSleep() -> Bool { audio.markSystemSleepPending(for: recording); return false }
        XCTAssertTrue(isPending(700, asleep: newSleep()), "The newer sleep keeps its hold")

        XCTAssertFalse(isPending(800, asleep: false), "Mac in use, wake notice missed")
        XCTAssertFalse(isPending(801, asleep: true), "An ended hold stays ended")
    }

    private func makeAudio() throws -> Audio {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SystemSleepHoldTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return Audio(paths: CoreStoragePaths(
            transcripts: directory.appendingPathComponent("captures/meetings", isDirectory: true),
            speakerDB: directory.appendingPathComponent("state/speakers.sqlite"),
            statsDB: directory.appendingPathComponent("state/stats.sqlite"),
            failedQueue: directory.appendingPathComponent("state/failed_transcriptions.json"),
            speakerClips: directory.appendingPathComponent("tmp/recordings/speaker_clips", isDirectory: true),
            audioCaptures: directory.appendingPathComponent("tmp/recordings", isDirectory: true),
            logs: directory.appendingPathComponent("logs", isDirectory: true)
        ))
    }
}
