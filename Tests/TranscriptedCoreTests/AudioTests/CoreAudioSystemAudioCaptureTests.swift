import XCTest
import AVFoundation
import Combine
import CoreAudio
@testable import TranscriptedCore

/// Promise: CoreAudioSystemAudioCapture preserves queued audio and pads gaps on
/// ring-buffer overflow and host-clock reconnects, distinguishes quiet Macs from
/// deaf taps under the silence watchdog, and releases/rebuilds cleanly across
/// sleep and wake without burning the stall budget.
final class CoreAudioSystemAudioCaptureTests: XCTestCase {

    // MARK: - Test HAL Harness

    private func overflow(_ capture: CoreAudioSystemAudioCapture, _ hal: HAL) {
        for _ in 0...CoreAudioTapBufferRing.defaultCapacity { capture.receiveForTesting(hal.buffer()) }
    }

    private func tick(
        _ capture: CoreAudioSystemAudioCapture,
        _ hal: HAL,
        count: Int,
        step: TimeInterval = 1,
        signal: Float = 0
    ) {
        for _ in 0..<count {
            hal.now += step
            capture.receiveForTesting(hal.buffer(signal: signal))
            capture.drainForTesting()
        }
    }

    private func hostTime(_ seconds: TimeInterval) -> UInt64 {
        AudioConvertNanosToHostTime(UInt64(seconds * 1_000_000_000))
    }

    private final class HAL: @unchecked Sendable {
        var format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
        var now: TimeInterval = 100
        var starts = 0, prepares = 0, stops = 0
        var rejectStart = false, otherAudioPlaying = false, macLooksAsleep = false

        func makeCapture() -> CoreAudioSystemAudioCapture {
            CoreAudioSystemAudioCapture(hardwareHooks: .init(
                prepare: { self.prepares += 1; return self.format },
                start: {
                    self.starts += 1
                    if self.rejectStart { throw NSError(domain: "HALTest", code: 1) }
                },
                stop: { self.stops += 1 },
                currentFormat: { self.format },
                otherAudioIsPlaying: { self.otherAudioPlaying }
            ), clock: { self.now }, macLooksAsleep: { self.macLooksAsleep })
        }

        func buffer(frames: AVAudioFrameCount = 8, signal: Float = 0) -> AVAudioPCMBuffer {
            let result = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
            result.frameLength = frames
            for item in UnsafeMutableAudioBufferListPointer(result.mutableAudioBufferList) {
                memset(item.mData!, 0, Int(item.mDataByteSize))
            }
            if signal != 0 { result.floatChannelData![0][0] = signal }
            return result
        }
    }

    // MARK: - Ring-Buffer Overflow & Padding

    func testOverflowAtFinishTerminatesWithoutAppendingAcrossGap() throws {
        let hal = HAL(), capture = hal.makeCapture()
        var frames = 0, messages: [String?] = []
        let sub = capture.errorMessagePublisher.sink { messages.append($0) }
        defer { withExtendedLifetime(sub) {}; capture.stopSync() }

        try capture.start { frames += Int($0.frameLength) }
        capture.receiveForTesting(hal.buffer())
        capture.drainForTesting()
        overflow(capture, hal)
        capture.finishAndDrain()
        capture.receiveForTesting(hal.buffer())
        capture.drainForTesting()

        XCTAssertEqual(frames, 8 + 8 * CoreAudioTapBufferRing.defaultCapacity)
        XCTAssertEqual(capture.bufferSuccessRate, 0)
        XCTAssertTrue(messages.contains { $0?.contains("overflow") == true })
    }

    func testOverflowKeepsQueuedAudioAndReconnectsQuietly() throws {
        let hal = HAL(), capture = hal.makeCapture()
        var frames = 0, events: [SystemAudioRecoveryEvent] = [], messages: [String?] = []
        let subs = (
            capture.recoveryEventPublisher.sink { events.append($0) },
            capture.errorMessagePublisher.sink { messages.append($0) }
        )
        defer { withExtendedLifetime(subs) {}; capture.stopSync() }

        try capture.start { frames += Int($0.frameLength) }
        overflow(capture, hal)
        capture.drainForTesting()

        XCTAssertEqual(frames, 8 * CoreAudioTapBufferRing.defaultCapacity, "Queued audio before the hole is kept")
        XCTAssertEqual(hal.starts, 2, "Overflow rebuilds the tap instead of ending system audio")
        XCTAssertEqual(events, [.fellBehind], "Falling behind is not a route change")

        tick(capture, hal, count: 1, step: 0.1)
        XCTAssertEqual(frames, 8 * CoreAudioTapBufferRing.defaultCapacity + 8)
        guard case .gap = events.last else { return XCTFail("The hole must be padded") }
        XCTAssertFalse(messages.contains { $0?.contains("failed") == true || $0?.contains("reconnecting") == true })
    }

    func testRepeatedOverflowsStillEndCleanly() throws {
        let hal = HAL(), capture = hal.makeCapture()
        var frames = 0, messages: [String?] = []
        let sub = capture.errorMessagePublisher.sink { messages.append($0) }
        defer { withExtendedLifetime(sub) {}; capture.stopSync() }

        try capture.start { frames += Int($0.frameLength) }
        for _ in 0..<CoreAudioSystemAudioCapture.maxOverflowReconnects {
            overflow(capture, hal); capture.drainForTesting()
            capture.receiveForTesting(hal.buffer()); capture.drainForTesting()
        }
        XCTAssertEqual(hal.starts, 1 + CoreAudioSystemAudioCapture.maxOverflowReconnects)
        XCTAssertFalse(messages.contains { $0?.contains("failed") == true })

        let beforeLast = frames
        overflow(capture, hal); capture.drainForTesting()
        XCTAssertEqual(hal.starts, 1 + CoreAudioSystemAudioCapture.maxOverflowReconnects)
        XCTAssertTrue(messages.last??.contains("overflow") == true)
        XCTAssertEqual(frames - beforeLast, 8 * CoreAudioTapBufferRing.defaultCapacity)
    }

    func testOverflowPadCoversDroppedAudioAndLongHostClockStall() throws {
        // Without host stamps, lost frames back up the interruption start so the pad covers them.
        do {
            let hal = HAL(), capture = hal.makeCapture()
            var events: [SystemAudioRecoveryEvent] = []
            let sub = capture.recoveryEventPublisher.sink { events.append($0) }
            defer { withExtendedLifetime(sub) {}; capture.stopSync() }

            try capture.start { _ in }
            for _ in 0..<CoreAudioTapBufferRing.defaultCapacity { capture.receiveForTesting(hal.buffer()) }
            for _ in 0..<5 { capture.receiveForTesting(hal.buffer(frames: 48_000)) }
            hal.now += 6; capture.drainForTesting()
            XCTAssertEqual(hal.starts, 2)
            tick(capture, hal, count: 1, step: 0.2)
            guard case .gap(let duration) = events.last else { return XCTFail("Missing overflow pad") }
            XCTAssertEqual(duration, 5.2, accuracy: 0.001, "5 s dropped plus the 0.2 s rebuild")
        }

        // With host stamps, a stall longer than the plausibility bound keeps the exact host-clock pad.
        do {
            let hal = HAL(), capture = hal.makeCapture()
            var events: [SystemAudioRecoveryEvent] = []
            let sub = capture.recoveryEventPublisher.sink { events.append($0) }
            defer { withExtendedLifetime(sub) {}; capture.stopSync() }

            try capture.start { _ in }
            let firstStart: TimeInterval = 5_000
            let bufferSeconds = 8.0 / 48_000
            for index in 0..<CoreAudioTapBufferRing.defaultCapacity {
                capture.receiveForTesting(hal.buffer(), hostTime: hostTime(firstStart + Double(index) * bufferSeconds))
            }
            let lastEnd = firstStart + Double(CoreAudioTapBufferRing.defaultCapacity) * bufferSeconds
            for _ in 0..<10 { capture.receiveForTesting(hal.buffer(frames: 48_000)) }
            hal.now += 10.1; capture.drainForTesting()
            hal.now += 0.2
            capture.receiveForTesting(hal.buffer(), hostTime: hostTime(lastEnd + 10.3))
            capture.drainForTesting()
            guard case .gap(let duration) = events.last else { return XCTFail("Missing host-clock overflow pad") }
            XCTAssertEqual(duration, 10.3, accuracy: 0.001)
        }
    }

    func testOverflowBeforeAReconnectsPadSkipsHeldAudioAndPadsOnce() throws {
        let hal = HAL(), capture = hal.makeCapture()
        var frames = 0, events: [SystemAudioRecoveryEvent] = []
        let sub = capture.recoveryEventPublisher.sink { events.append($0) }
        defer { withExtendedLifetime(sub) {}; capture.stopSync() }

        try capture.start { frames += Int($0.frameLength) }
        capture.invalidateFormatForTesting(); capture.drainForTesting()
        XCTAssertEqual(events, [.deviceSwitch])

        overflow(capture, hal); hal.now += 1.5; capture.drainForTesting()
        XCTAssertEqual(frames, 0, "Audio queued while the write-hold is on is not delivered")
        XCTAssertEqual(hal.starts, 3)
        XCTAssertEqual(events, [.deviceSwitch, .recoveryAbandoned, .fellBehind])

        tick(capture, hal, count: 1, step: 0.2)
        XCTAssertEqual(frames, 8)
        guard case .gap(let duration) = events.last else { return XCTFail("Missing pad") }
        XCTAssertEqual(duration, 1.7, accuracy: 0.001, "One pad covers from the first reconnect's start")
    }

    // MARK: - Host-Clock Reconnect Padding & Format Changes

    func testReconnectPadUsesHostClockStampsAndFallsBackToDrainClock() throws {
        XCTAssertEqual(CoreAudioSystemAudioCapture.interruptionGap(clockGap: 0.3, lastDeliveredEnd: nil, firstNewStart: 10), 0.3)
        XCTAssertEqual(CoreAudioSystemAudioCapture.interruptionGap(clockGap: 0.3, lastDeliveredEnd: 10, firstNewStart: 9), 0.3)
        XCTAssertEqual(CoreAudioSystemAudioCapture.interruptionGap(clockGap: 0.3, lastDeliveredEnd: 10, firstNewStart: 100), 0.3)
        XCTAssertEqual(CoreAudioSystemAudioCapture.interruptionGap(clockGap: 0.3, lastDeliveredEnd: 10, firstNewStart: 10.29), 0.29, accuracy: 0.000_001)

        let hal = HAL(), capture = hal.makeCapture()
        var events: [SystemAudioRecoveryEvent] = []
        let sub = capture.recoveryEventPublisher.sink { events.append($0) }
        defer { withExtendedLifetime(sub) {}; capture.stopSync() }

        try capture.start { _ in }
        let firstStart: TimeInterval = 5_000
        capture.receiveForTesting(hal.buffer(), hostTime: hostTime(firstStart)); capture.drainForTesting()
        capture.invalidateFormatForTesting(); capture.drainForTesting()
        XCTAssertEqual(hal.starts, 2)

        let lastEnd = firstStart + 8.0 / 48_000
        hal.now += 0.52
        capture.receiveForTesting(hal.buffer(), hostTime: hostTime(lastEnd + 0.5)); capture.drainForTesting()
        guard case .gap(let duration) = events.last else { return XCTFail("Missing recovery gap") }
        XCTAssertEqual(duration, 0.5, accuracy: 0.001)
    }

    func testOnlyRouteReconnectsReportADeviceSwitch() {
        typealias Capture = CoreAudioSystemAudioCapture
        XCTAssertEqual(Capture.recoveryEvent(for: .formatChange), .deviceSwitch)
        XCTAssertEqual(Capture.recoveryEvent(for: .stall), .deviceSwitch)
        XCTAssertEqual(Capture.recoveryEvent(for: .systemWake), .systemWake)
        XCTAssertEqual(Capture.recoveryEvent(for: .silentAfterWake), .systemWake)
        XCTAssertEqual(Capture.recoveryEvent(for: .overflow), .fellBehind)
    }

    func testOutputRateChangeResamplesAndBufferSizeChangeChecksFormatImmediately() throws {
        let hal = HAL(), capture = hal.makeCapture()
        var delivered: [AVAudioPCMBuffer] = []
        defer { capture.stopSync() }

        try capture.start { delivered.append($0) }
        capture.receiveForTesting(hal.buffer()); capture.drainForTesting()
        XCTAssertEqual(delivered.count, 1)

        hal.format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 2, interleaved: false)!
        hal.now += 0.01
        capture.receiveForTesting(hal.buffer(frames: 4)); capture.drainForTesting()
        XCTAssertEqual(hal.starts, 2)
        XCTAssertEqual(delivered.count, 1, "New-rate buffer is not delivered under the old format")
        XCTAssertEqual(capture.audioFormat?.sampleRate, 48_000, "Host WAV keeps its original rate")

        let input = hal.buffer(frames: 2_400)
        for channel in UnsafeMutableAudioBufferListPointer(input.mutableAudioBufferList) {
            let samples = channel.mData!.assumingMemoryBound(to: Float.self)
            for index in 0..<2_400 { samples[index] = sinf(Float(index) * 0.05) * 0.5 }
        }
        hal.now += 0.1; capture.receiveForTesting(input); capture.drainForTesting()
        let resampledFrames = delivered.dropFirst().reduce(0) { $0 + Int($1.frameLength) }
        XCTAssertTrue(delivered.allSatisfy { $0.format.sampleRate == 48_000 })
        XCTAssertGreaterThan(resampledFrames, 3_600)
        XCTAssertLessThanOrEqual(resampledFrames, 4_800 + 64)
    }

    // MARK: - Silence Watchdog

    func testQuietBuffersBeyondWatchdogThenSignalStayInSameCapture() throws {
        let hal = HAL(), capture = hal.makeCapture()
        let attempt = SystemAudioCaptureStartAttempt(capture: capture)
        var frames = 0, events: [SystemAudioRecoveryEvent] = []
        let sub = capture.recoveryEventPublisher.sink { events.append($0) }
        defer { withExtendedLifetime(sub) {}; capture.stopSync() }

        try attempt.startIfNotCancelled { buffer in
            attempt.observeSignal(buffer)
            frames += Int(buffer.frameLength)
        }
        tick(capture, hal, count: 16, step: 0.5)
        XCTAssertEqual(frames, 128)
        XCTAssertFalse(attempt.hasObservedSignal)
        XCTAssertFalse(capture.isNotHearingPlayback)

        capture.receiveForTesting(hal.buffer(signal: 0.25)); capture.drainForTesting()
        XCTAssertEqual(frames, 136)
        XCTAssertTrue(attempt.hasObservedSignal)
        XCTAssertEqual(hal.starts, 1)
        XCTAssertTrue(events.isEmpty, "Amplitude silence on a quiet Mac must not trigger reconnects")
    }

    func testStartWatchRebuildsOnceReportsUnheardAndClearsOnSameTapSignal() throws {
        let hal = HAL(), capture = hal.makeCapture()
        var events: [SystemAudioRecoveryEvent] = [], messages: [String?] = []
        let subs = (
            capture.recoveryEventPublisher.sink { events.append($0) },
            capture.errorMessagePublisher.sink { messages.append($0) }
        )
        defer { withExtendedLifetime(subs) {}; capture.stopSync() }

        try capture.start { _ in }
        hal.otherAudioPlaying = true
        tick(capture, hal, count: Int(SystemAudioSilenceWatch.silenceSeconds) + 1)
        XCTAssertEqual(hal.starts, 2, "Zeros while another app plays get one fresh tap")
        XCTAssertFalse(events.contains(.deviceSwitch))

        tick(capture, hal, count: 20)
        XCTAssertEqual(hal.starts, 2, "Only one rebuild per watch")
        XCTAssertFalse(capture.isNotHearingPlayback)

        tick(capture, hal, count: Int(SystemAudioSilenceWatch.unheardReportSeconds))
        XCTAssertTrue(capture.isNotHearingPlayback)
        XCTAssertEqual(capture.diagnostics.silentPlaybackReconnects, 1)
        XCTAssertTrue(capture.diagnostics.unheardPlayback)
        XCTAssertFalse(capture.diagnostics.silentAfterWakeUnresolved)
        XCTAssertFalse(messages.contains { $0?.contains("reconnecting") == true })

        tick(capture, hal, count: 1, signal: 0.25)
        XCTAssertFalse(capture.isNotHearingPlayback, "Real signal clears the warning")
        XCTAssertFalse(capture.didLosePlayback, "Same untouched tap heard it, so the call was only quiet")
        XCTAssertFalse(capture.diagnostics.unheardPlayback)
    }

    func testZerosAfterSignalRebuildOnceThenConfirmLossAfterOutputChange() throws {
        let hal = HAL(), capture = hal.makeCapture()
        defer { capture.stopSync() }

        try capture.start { _ in }
        hal.otherAudioPlaying = true
        tick(capture, hal, count: 1, step: 0.1, signal: 0.25)
        tick(capture, hal, count: 30)
        XCTAssertEqual(hal.starts, 2, "Zeros after signal while another app plays get one fresh tap")
        XCTAssertFalse(capture.isNotHearingPlayback)

        tick(capture, hal, count: Int(SystemAudioSilenceWatch.unheardReportSeconds) + 5)
        XCTAssertEqual(hal.starts, 2)
        XCTAssertTrue(capture.isNotHearingPlayback)

        capture.defaultOutputChangedForTesting()
        tick(capture, hal, count: 1, signal: 0.25)
        XCTAssertFalse(capture.isNotHearingPlayback)
        XCTAssertTrue(capture.didLosePlayback, "Signal that needed a new output proves the call was lost")
        XCTAssertTrue(capture.diagnostics.unheardPlayback)
    }

    func testOutputChangeAfterReportGetsOneMoreRebuild() throws {
        let hal = HAL(), capture = hal.makeCapture()
        var frames = 0
        defer { capture.stopSync() }

        try capture.start { frames += Int($0.frameLength) }
        hal.otherAudioPlaying = true
        tick(capture, hal, count: Int(SystemAudioSilenceWatch.unheardReportSeconds) + 30)
        XCTAssertTrue(capture.isNotHearingPlayback)
        XCTAssertEqual(hal.starts, 2)

        tick(capture, hal, count: 600)
        XCTAssertEqual(hal.starts, 2, "Nothing changed, so nothing is rebuilt")

        capture.defaultOutputChangedForTesting()
        tick(capture, hal, count: Int(SystemAudioSilenceWatch.silenceSeconds) + 1)
        XCTAssertEqual(hal.starts, 3, "Still silent on the new output: one fresh tap")
        XCTAssertTrue(capture.isNotHearingPlayback, "The warning stays until the call is heard")

        for _ in 0..<5 {
            capture.defaultOutputChangedForTesting()
            tick(capture, hal, count: 30)
        }
        XCTAssertEqual(hal.starts, 3, "A flapping output can't keep rebuilding")

        let before = frames
        tick(capture, hal, count: 1, signal: 0.25)
        XCTAssertEqual(frames, before + 8, "Audio still reaches the recording")
        XCTAssertFalse(capture.isNotHearingPlayback)
        XCTAssertTrue(capture.didLosePlayback)
    }

    func testOutputChangeThatBringsTheCallBackNeedsNoRebuild() throws {
        let hal = HAL(), capture = hal.makeCapture()
        defer { capture.stopSync() }

        try capture.start { _ in }
        hal.otherAudioPlaying = true
        tick(capture, hal, count: Int(SystemAudioSilenceWatch.unheardReportSeconds) + 30)
        capture.defaultOutputChangedForTesting()
        tick(capture, hal, count: 30, signal: 0.25)
        XCTAssertEqual(hal.starts, 2, "A tap that hears the new output is never cut")
        XCTAssertFalse(capture.isNotHearingPlayback)
    }

    func testOutputChangeOnAQuietMacAfterReportDoesNotRebuild() throws {
        let hal = HAL(), capture = hal.makeCapture()
        defer { capture.stopSync() }

        try capture.start { _ in }
        hal.otherAudioPlaying = true
        tick(capture, hal, count: Int(SystemAudioSilenceWatch.unheardReportSeconds) + 30)
        hal.otherAudioPlaying = false
        capture.defaultOutputChangedForTesting()
        tick(capture, hal, count: 60)
        XCTAssertEqual(hal.starts, 2, "Zeros with nothing playing are not a broken tap")
    }

    func testMidRecordingRebuildsAreBounded() throws {
        let hal = HAL(), capture = hal.makeCapture()
        defer { capture.stopSync() }

        try capture.start { _ in }
        hal.otherAudioPlaying = true
        for _ in 0..<(SystemAudioSignalTracker.maxRebuilds + 3) {
            tick(capture, hal, count: 1, step: 0.1, signal: 0.25)
            tick(capture, hal, count: 20)
        }
        XCTAssertEqual(hal.starts, 1 + SystemAudioSignalTracker.maxRebuilds)
    }

    // MARK: - Sleep / Wake Recovery

    func testSleepReleasesTapSynchronouslyAndWakeBuildsFreshOne() throws {
        let hal = HAL(), capture = hal.makeCapture()
        var frames = 0, events: [SystemAudioRecoveryEvent] = []
        let sub = capture.recoveryEventPublisher.sink { events.append($0) }
        defer { withExtendedLifetime(sub) {}; capture.stopSync() }

        try capture.start { frames += Int($0.frameLength) }
        capture.receiveForTesting(hal.buffer())
        capture.prepareForSystemSleep()
        XCTAssertEqual(hal.stops, 1, "Tap is released before prepareForSystemSleep returns")
        XCTAssertEqual(frames, 8, "Audio queued before sleep is kept")

        capture.receiveForTesting(hal.buffer()); capture.drainForTesting()
        XCTAssertEqual(frames, 8, "Nothing is attached while sleeping")

        capture.recoverAfterSystemWake(); capture.drainForTesting()
        XCTAssertEqual(hal.prepares, 2, "Wake builds a fresh tap")
        XCTAssertEqual(hal.starts, 2)

        tick(capture, hal, count: 1, step: 0.1)
        XCTAssertEqual(frames, 16)
        XCTAssertEqual(events.first, .systemWake)
        XCTAssertFalse(events.contains(.deviceSwitch) || events.contains(.recoveryAbandoned))
    }

    func testSleepSilenceAndMultipleWakesKeepTheStallReconnectBudget() throws {
        let hal = HAL(), capture = hal.makeCapture()
        var events: [SystemAudioRecoveryEvent] = [], messages: [String?] = []
        let subs = (
            capture.recoveryEventPublisher.sink { events.append($0) },
            capture.errorMessagePublisher.sink { messages.append($0) }
        )
        defer { withExtendedLifetime(subs) {}; capture.stopSync() }

        try capture.start { _ in }
        for sleep in 1...2 {
            capture.prepareForSystemSleep()
            hal.now += 4; capture.drainForTesting()
            XCTAssertEqual(hal.starts, sleep, "Sleep \(sleep): silence while falling asleep must not reconnect")
            capture.recoverAfterSystemWake(); capture.drainForTesting()
            XCTAssertEqual(hal.starts, sleep + 1, "Sleep \(sleep): wake reconnects")
            tick(capture, hal, count: 1, step: 0.1)
        }
        XCTAssertFalse(messages.contains { $0?.contains("reconnecting") == true })

        hal.now += 3.1; capture.drainForTesting()
        XCTAssertEqual(hal.starts, 4, "A real stall after both sleeps still gets its reconnect")
        XCTAssertEqual(capture.diagnostics.sleeps, 2)
        XCTAssertEqual(capture.diagnostics.wakeReconnects, 2)
        XCTAssertEqual(capture.diagnostics.stallReconnects, 1)
        XCTAssertFalse(events.contains(.recoveryAbandoned))
    }

    func testSilentTapAfterWakeReconnectsOnlyWhileOtherAudioPlays() throws {
        let hal = HAL(), capture = hal.makeCapture()
        var events: [SystemAudioRecoveryEvent] = []
        let sub = capture.recoveryEventPublisher.sink { events.append($0) }
        defer { withExtendedLifetime(sub) {}; capture.stopSync() }

        try capture.start { _ in }
        capture.prepareForSystemSleep()
        capture.recoverAfterSystemWake(); capture.drainForTesting()
        XCTAssertEqual(hal.starts, 2)

        tick(capture, hal, count: 5)
        XCTAssertEqual(hal.starts, 2, "Zeros on a quiet Mac are real audio, not a broken tap")

        hal.otherAudioPlaying = true
        tick(capture, hal, count: 1)
        XCTAssertEqual(hal.starts, 3, "A deaf tap while another app plays is rebuilt")

        tick(capture, hal, count: 30)
        XCTAssertEqual(hal.starts, 2 + CoreAudioSystemAudioCapture.maxWakeSilenceReconnects)
        XCTAssertFalse(events.contains(.deviceSwitch))
    }

    func testWakeTapWithNoBuffersRetriesRebuildWithoutBurningStallBudget() throws {
        let hal = HAL(), capture = hal.makeCapture()
        var events: [SystemAudioRecoveryEvent] = [], messages: [String?] = []
        let subs = (
            capture.recoveryEventPublisher.sink { events.append($0) },
            capture.errorMessagePublisher.sink { messages.append($0) }
        )
        defer { withExtendedLifetime(subs) {}; capture.stopSync() }

        try capture.start { _ in }
        capture.recoverAfterSystemWake(); capture.drainForTesting()
        hal.now += 3.1; capture.drainForTesting()
        XCTAssertEqual(capture.diagnostics.rebuildRetries, 1)
        XCTAssertEqual(capture.diagnostics.stallReconnects, 0)
        XCTAssertEqual(events, [.systemWake])
        XCTAssertFalse(messages.contains { $0?.contains("reconnecting") == true })

        hal.now += CoreAudioSystemAudioCapture.rebuildRetryDelay(attempt: 1); capture.drainForTesting()
        XCTAssertEqual(hal.starts, 3)
        capture.receiveForTesting(hal.buffer()); capture.drainForTesting()

        hal.now += 3.1; capture.drainForTesting()
        XCTAssertEqual(hal.starts, 4, "A later real stall still gets its reconnect")
        XCTAssertEqual(capture.diagnostics.stallReconnects, 1)
    }

    func testFailedWakeRebuildRetriesAreBoundedAndKeepWriteHoldBalanced() throws {
        let hal = HAL(), capture = hal.makeCapture()
        var events: [SystemAudioRecoveryEvent] = [], messages: [String?] = []
        let subs = (
            capture.recoveryEventPublisher.sink { events.append($0) },
            capture.errorMessagePublisher.sink { messages.append($0) }
        )
        defer { withExtendedLifetime(subs) {}; capture.stopSync() }

        try capture.start { _ in }
        hal.rejectStart = true
        capture.recoverAfterSystemWake(); capture.drainForTesting()
        for attempt in 1...CoreAudioSystemAudioCapture.maxRebuildRetries {
            hal.now += CoreAudioSystemAudioCapture.rebuildRetryDelay(attempt: attempt)
            capture.drainForTesting()
        }
        XCTAssertEqual(hal.starts, 2 + CoreAudioSystemAudioCapture.maxRebuildRetries)
        XCTAssertTrue(messages.last??.contains("could not reconnect") == true)
        XCTAssertEqual(events, [.systemWake, .recoveryAbandoned])
        hal.now += 60; capture.drainForTesting()
        XCTAssertEqual(hal.starts, 2 + CoreAudioSystemAudioCapture.maxRebuildRetries)
    }

    func testSleepThatNeverWakesExpiresHoldAndClearsOpenUnheardReport() throws {
        let hal = HAL(), capture = hal.makeCapture()
        defer { capture.stopSync() }

        try capture.start { _ in }
        hal.otherAudioPlaying = true
        tick(capture, hal, count: Int(SystemAudioSilenceWatch.unheardReportSeconds) + 30)
        XCTAssertTrue(capture.isNotHearingPlayback)

        capture.prepareForSystemSleep()
        XCTAssertFalse(capture.isNotHearingPlayback, "Sleep ends an open unheard report")
        XCTAssertTrue(capture.diagnostics.unheardPlayback)

        hal.now += 4; capture.drainForTesting()
        XCTAssertEqual(hal.starts, 2)

        hal.now += CoreAudioSystemAudioCapture.sleepPendingAwakeLimit; capture.drainForTesting()
        XCTAssertEqual(hal.starts, 3, "Awake time past the limit means sleep never happened")

        tick(capture, hal, count: 1, signal: 0.25)
        XCTAssertFalse(capture.didLosePlayback, "A wake rebuild is not proof the call was lost")
    }

    func testDarkWakesNeverSpendTheWakeRebuildBudget() throws {
        let hal = HAL(), capture = hal.makeCapture()
        var frames = 0, messages: [String?] = []
        let sub = capture.errorMessagePublisher.sink { messages.append($0) }
        defer { withExtendedLifetime(sub) {}; capture.stopSync() }

        try capture.start { frames += Int($0.frameLength) }
        capture.prepareForSystemSleep()

        // Lid shut: awake time adds up over several dark wakes, and the audio
        // hardware refuses to start.
        hal.macLooksAsleep = true
        hal.rejectStart = true
        for _ in 0..<600 { hal.now += 1; capture.drainForTesting() }
        XCTAssertEqual(hal.starts, 1, "Nothing is rebuilt while the lid is shut")
        XCTAssertEqual(capture.diagnostics.rebuildRetries, 0)
        XCTAssertFalse(messages.contains { $0?.contains("failed") == true })

        // Lid open: the wake notice brings system audio back.
        hal.macLooksAsleep = false
        hal.rejectStart = false
        capture.recoverAfterSystemWake(); capture.drainForTesting()
        XCTAssertEqual(hal.starts, 2)
        tick(capture, hal, count: 1, step: 0.1)
        XCTAssertEqual(frames, 8)
    }

    func testMissedWakeNoticeStillRecoversOnceTheMacIsInUse() throws {
        let hal = HAL(), capture = hal.makeCapture()
        defer { capture.stopSync() }

        try capture.start { _ in }
        capture.prepareForSystemSleep()
        hal.macLooksAsleep = true
        for _ in 0..<100 { hal.now += 1; capture.drainForTesting() }
        XCTAssertEqual(hal.starts, 1)

        hal.macLooksAsleep = false
        for _ in 0...Int(CoreAudioSystemAudioCapture.sleepPendingAwakeLimit) where hal.starts == 1 {
            hal.now += 1; capture.drainForTesting()
        }
        XCTAssertEqual(hal.starts, 2, "A lost wake notice can't leave system audio off for the meeting")
    }

    func testWakeDuringPendingReconnectKeepsWriteHoldBalanced() throws {
        let hal = HAL(), capture = hal.makeCapture()
        var events: [SystemAudioRecoveryEvent] = []
        let sub = capture.recoveryEventPublisher.sink { events.append($0) }
        defer { withExtendedLifetime(sub) {}; capture.stopSync() }

        try capture.start { _ in }
        hal.now += 3.1; capture.drainForTesting()
        XCTAssertEqual(events, [.deviceSwitch])

        hal.now += 1; capture.recoverAfterSystemWake(); capture.drainForTesting()
        XCTAssertEqual(events, [.deviceSwitch, .recoveryAbandoned, .systemWake])
        XCTAssertEqual(hal.starts, 3)

        tick(capture, hal, count: 1, step: 0.1)
        guard case .gap(let duration) = events.last else { return XCTFail("Missing recovery gap") }
        XCTAssertEqual(duration, 4.2, accuracy: 0.001, "Pad spans the whole interruption")
        let arms = events.filter { $0 == .deviceSwitch || $0 == .systemWake }.count
        XCTAssertEqual(arms, events.count - arms, "Every write-hold arm is balanced by one release")
    }
}
