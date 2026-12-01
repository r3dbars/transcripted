import XCTest
import AVFoundation
@testable import TranscriptedCore

/// Lock-owned list of first samples from callbacks that arrive off the test thread.
private final class LockedSamples: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [[Float]] = []

    var value: [[Float]] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        let samples = Array(UnsafeBufferPointer(
            start: buffer.floatChannelData![0],
            count: Int(buffer.frameLength)
        ))
        lock.lock()
        stored.append(samples)
        lock.unlock()
    }
}

/// Promise: dictated audio during a meeting is silent in the saved meeting
/// mic track. While dictation borrows the meeting mic, the saved WAV and the
/// live preview get silence of the same length (so the mic track stays aligned
/// with system audio), and the borrowing consumer still gets the real words.
final class MicDictationGateTests: XCTestCase {
    private static let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 48_000,
        channels: 1,
        interleaved: false
    )!
    private static let frames: AVAudioFrameCount = 128

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MicDictationGateTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func makeAudio(root: URL) -> Audio {
        Audio(paths: CoreStoragePaths(
            transcripts: root.appendingPathComponent("captures/meetings", isDirectory: true),
            speakerDB: root.appendingPathComponent("state/speakers.sqlite"),
            statsDB: root.appendingPathComponent("state/stats.sqlite"),
            failedQueue: root.appendingPathComponent("state/failed_transcriptions.json"),
            speakerClips: root.appendingPathComponent("tmp/recordings/speaker_clips", isDirectory: true),
            audioCaptures: root.appendingPathComponent("tmp/recordings", isDirectory: true),
            logs: root.appendingPathComponent("logs", isDirectory: true)
        ))
    }

    /// A buffer that is loud on every frame, so a single surviving sample
    /// would show up in the saved track.
    private func makeSpeech(level: Float) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: Self.frames)!
        buffer.frameLength = Self.frames
        let samples = buffer.floatChannelData![0]
        for frame in 0..<Int(Self.frames) {
            samples[frame] = frame.isMultiple(of: 2) ? level : -level
        }
        return buffer
    }

    private struct Harness {
        let audio: Audio
        let url: URL
        let writer: AVAudioFile
        let writeContext: MicPCMWriteContext
    }

    private func startRecording(root: URL) throws -> Harness {
        let audio = makeAudio(root: root)
        audio.prepareForNewRecordingStart()
        // Keep the saved samples equal to the input so values are exact.
        audio.realtimeAGC = nil
        let generation = audio.recordingSessionGeneration
        let url = root.appendingPathComponent("mic.wav")
        let writer = try AVAudioFile(
            forWriting: url,
            settings: Self.format.settings,
            commonFormat: Self.format.commonFormat,
            interleaved: Self.format.isInterleaved
        )
        XCTAssertTrue(
            audio.micAudioFileOwnership.installSessionWriter(writer, generation: generation).didInstall
        )
        return Harness(
            audio: audio,
            url: url,
            writer: writer,
            writeContext: MicPCMWriteContext(generation: generation, muteTimeline: audio.meetingMicMuteSessions.timeline(for: generation), monoFormat: Self.format, inputChannelCount: 1).forNewTap(start: 1)
        )
    }

    private func savedSamples(_ harness: Harness) throws -> [Float] {
        harness.audio.micAudioFileQueue.sync {}
        harness.writer.close()
        let saved = try AVAudioFile(forReading: harness.url)
        // One read can return fewer frames than asked on long files, so read
        // until the file is exhausted.
        let chunk: AVAudioFrameCount = 65_536
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: saved.processingFormat, frameCapacity: chunk))
        var samples: [Float] = []
        samples.reserveCapacity(Int(saved.length))
        while saved.framePosition < saved.length {
            try saved.read(into: pcm, frameCount: chunk)
            guard pcm.frameLength > 0 else { break }
            samples += UnsafeBufferPointer(start: pcm.floatChannelData![0], count: Int(pcm.frameLength))
        }
        return samples
    }

    func testDictationWhileMeetingRecordsIsSilentInSavedMicTrack() async throws {
        let harness = try startRecording(root: try makeRoot())
        let audio = harness.audio
        let borrowed = LockedSamples()
        audio.onMicPCMBuffer = { borrowed.append($0) }
        defer { audio.onMicPCMBuffer = nil }

        // Meeting speech, then dictation borrows the mic, then meeting again.
        audio.handleMicBuffer(makeSpeech(level: 0.25), writeContext: harness.writeContext)
        audio.isMicGatedForBorrowedDictation = true
        audio.handleMicBuffer(makeSpeech(level: 0.5), writeContext: harness.writeContext)
        audio.handleMicBuffer(makeSpeech(level: 0.5), writeContext: harness.writeContext)
        audio.isMicGatedForBorrowedDictation = false
        audio.handleMicBuffer(makeSpeech(level: 0.75), writeContext: harness.writeContext)
        await audio.flushMicHostPCMBufferFanout()

        let saved = try savedSamples(harness)
        let n = Int(Self.frames)
        XCTAssertEqual(saved.count, 4 * n, "Gated time must stay in the track as silence, not be cut out")
        XCTAssertEqual(saved[0..<n].map(abs).max() ?? 0, 0.25, accuracy: 0.0001, "Meeting speech before dictation is kept")
        XCTAssertEqual(saved[n..<(3 * n)].map(abs).max(), 0, "Dictated words must not reach the saved mic track")
        XCTAssertEqual(saved[(3 * n)...].map(abs).max() ?? 0, 0.75, accuracy: 0.0001, "Meeting speech after dictation is kept")

        // Dictation still hears the real words.
        let delivered = borrowed.value
        XCTAssertEqual(delivered.count, 4)
        XCTAssertEqual(delivered[1].map(abs).max() ?? 0, 0.5, accuracy: 0.0001)
        XCTAssertEqual(delivered[2].map(abs).max() ?? 0, 0.5, accuracy: 0.0001)
    }

    func testUnknownAndFutureStampsPassOnlyWithoutMuteHistory() throws {
        let harness = try startRecording(root: try makeRoot())
        let speech = makeSpeech(level: 0.5)
        for cycle in 0..<2 {
            if cycle == 1 {
                harness.writeContext.muteTimeline.setMuted(true, clock: { 10 })
                harness.writeContext.muteTimeline.setMuted(false, clock: { 11 })
            }
            for stamp in [0.0, Double.greatestFiniteMagnitude] {
                harness.audio.handleMicBuffer(speech, timing: .native(hostSeconds: stamp), writeContext: harness.writeContext)
            }
        }
        let samples = try savedSamples(harness)
        XCTAssertEqual(samples.prefix(2 * Int(Self.frames)).map(abs).min(), 0.5)
        XCTAssertEqual(samples.suffix(2 * Int(Self.frames)).map(abs).max(), 0)
    }

    func testMeetingMutePreservesFramesInFileAndLivePreviewAcrossTapReplacement() async throws {
        let harness = try startRecording(root: try makeRoot())
        let audio = harness.audio
        let host = LockedSamples()
        audio.onMicPCMBuffer = { host.append($0) }
        let preview = LockedSamples()
        audio.onLivePCMBuffer = { buffer, source, _, _ in
            if source == .microphone { preview.append(buffer) }
        }
        audio.setLivePCMDeliveryEnabled(true, previewEpoch: 1)

        let speech = makeSpeech(level: 0.5)
        audio.handleMicBuffer(speech, timing: .native(hostSeconds: 10), writeContext: harness.writeContext)
        harness.writeContext.muteTimeline.setMuted(true, clock: { 20 })
        let replacementTap = harness.writeContext.forNewTap(start: 18)
        // Inside the new route's lifetime, but before a mute already observed
        // by receipt. The replacement has no continuous predecessor.
        audio.handleMicBuffer(speech, timing: .native(hostSeconds: 19, received: 21), writeContext: replacementTap)
        audio.handleMicBuffer(speech, timing: .native(hostSeconds: 9, received: 24), writeContext: replacementTap)
        audio.isMicGatedForBorrowedDictation = true
        audio.handleMicBuffer(speech, timing: .native(hostSeconds: 25, received: 26), writeContext: replacementTap)
        audio.isMicGatedForBorrowedDictation = false
        audio.handleMicBuffer(speech, timing: .native(hostSeconds: 9, received: 27), writeContext: replacementTap)
        harness.writeContext.muteTimeline.setMuted(false, clock: { 30 })
        audio.handleMicBuffer(speech, timing: .native(hostSeconds: 35), writeContext: replacementTap)

        await withCheckedContinuation { continuation in
            audio.livePCMDelivery.flush { continuation.resume() }
        }
        await audio.flushMicHostPCMBufferFanout()
        let saved = try savedSamples(harness)
        XCTAssertEqual(host.value.flatMap { $0 }, saved)
        XCTAssertEqual(saved.count, 6 * Int(Self.frames))
        XCTAssertEqual(preview.value.flatMap { $0 }, saved)
        XCTAssertEqual(preview.value.map { $0.map(abs).max() }, [0.5, 0, 0, 0, 0, 0.5])
    }

    func testPinnedRingDrainedAfterUnmuteProtectsEverySink() async throws {
        let harness = try startRecording(root: try makeRoot())
        let audio = harness.audio
        let hal = PinnedMicrophoneCaptureTests.HAL()
        hal.now = 1
        let capture = hal.makeCapture(deviceID: 41, configuration: .init(padsGapsWithSilence: false))
        let format = try capture.prepare()
        audio.pinnedMicrophoneCapture = capture
        let prepared = PreparedPinnedMeetingMicrophone(
            capture: capture, deviceID: 41, recordingFormat: format,
            recordingSnapshot: try XCTUnwrap(AudioRecordingFormatPolicy.snapshot(format))
        )
        try audio.startPinnedMeetingMicrophone(prepared, writeContext: harness.writeContext,
                                              sessionGeneration: harness.writeContext.generation)
        defer { capture.stop() }
        let host = LockedSamples(), preview = LockedSamples()
        audio.onMicPCMBuffer = { host.append($0) }
        audio.onLivePCMBuffer = { buffer, _, _, _ in preview.append(buffer) }
        audio.setLivePCMDeliveryEnabled(true, previewEpoch: 1)
        capture.receiveForTesting(hal.buffer(frames: 1, value: 0.125), hostSeconds: 9, received: 9.01)
        capture.drainForTesting()
        harness.writeContext.muteTimeline.setMuted(true, clock: { 10 })
        // The device reports the next pre-mute timestamp for a packet that
        // the callback actually received during mute.
        capture.receiveForTesting(hal.buffer(frames: 1, value: 0.75),
                                  hostSeconds: 9 + 1 / format.sampleRate, received: 10.1)
        capture.receiveForTesting(hal.buffer(frames: 1, value: 0.5),
                                  hostSeconds: 11, received: 11.01)
        capture.receiveForTesting(hal.buffer(frames: 1, value: 0.75), hostSeconds: 9, received: 11.1)
        capture.receiveForTesting(hal.buffer(frames: 1, value: 0.75), hostSeconds: 0, received: 11.2)
        harness.writeContext.muteTimeline.setMuted(false, clock: { 12 })
        capture.receiveForTesting(hal.buffer(frames: 1, value: 0.25),
                                  hostSeconds: 13, received: 13.01)
        capture.drainForTesting()
        await audio.flushMicHostPCMBufferFanout()
        await withCheckedContinuation { continuation in
            audio.livePCMDelivery.flush { continuation.resume() }
        }
        let expected: [Float] = [0.125, 0, 0, 0, 0, 0.25]
        XCTAssertEqual(try savedSamples(harness), expected)
        XCTAssertEqual(host.value.flatMap { $0 }, expected)
        XCTAssertEqual(preview.value.flatMap { $0 }, expected)
    }

    @MainActor
    func testPinnedMutedSpeechPublishesRoomActivityForCallEndWarning() async throws {
        let harness = try startRecording(root: try makeRoot())
        let hal = PinnedMicrophoneCaptureTests.HAL()
        hal.now = 1
        let capture = hal.makeCapture(deviceID: 41)
        let format = try capture.prepare()
        harness.audio.pinnedMicrophoneCapture = capture
        try harness.audio.startPinnedMeetingMicrophone(
            PreparedPinnedMeetingMicrophone(capture: capture, deviceID: 41, recordingFormat: format,
                                            recordingSnapshot: try XCTUnwrap(AudioRecordingFormatPolicy.snapshot(format))),
            writeContext: harness.writeContext, sessionGeneration: harness.writeContext.generation
        )
        defer { capture.stop() }
        harness.writeContext.muteTimeline.setMuted(true, clock: { 10 })
        capture.receiveForTesting(hal.buffer(frames: 128, value: 0.5), hostSeconds: 11)
        capture.drainForTesting()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertGreaterThan(harness.audio.audioLevel, 0.8)
        XCTAssertFalse(harness.audio.isSilent)
        XCTAssertEqual(try savedSamples(harness).map(abs).max(), 0)
    }

    func testEngineCaptureTimeRedactsOnlyFramesOverlappingMuteEdges() throws {
        let harness = try startRecording(root: try makeRoot())
        let timeline = harness.writeContext.muteTimeline
        let ticks = AVAudioTime.hostTime(forSeconds: 100)
        let start = Double(ticks) * PinnedMicrophoneBufferRing.secondsPerHostTick
        let rate = Self.format.sampleRate
        timeline.setMuted(true, clock: { start + 1.5 / rate })
        timeline.setMuted(false, clock: { start + 3 / rate })
        timeline.setMuted(true, clock: { start + 5 / rate })
        timeline.setMuted(false, clock: { start + 6.5 / rate })
        let speech = makeSpeech(level: 0.5)
        harness.audio.handleMicBuffer(speech, timing: MicCaptureTiming(AVAudioTime(hostTime: ticks)),
                                      writeContext: harness.writeContext)
        let sampleOnly = AVAudioTime(sampleTime: 4800, atRate: rate)
        harness.audio.handleMicBuffer(speech, timing: MicCaptureTiming(sampleOnly),
                                      writeContext: harness.writeContext)
        let saved = try savedSamples(harness)
        var expected = Array(repeating: Float(0.5), count: Int(Self.frames))
        for index in [1, 2, 5, 6] { expected[index] = 0 }
        expected += Array(repeating: 0, count: Int(Self.frames))
        XCTAssertEqual(saved.map(abs), expected)
    }

    func testAdjacentPreMuteTimestampCannotReopenAudioAfterUnmute() throws {
        let harness = try startRecording(root: try makeRoot())
        let timeline = harness.writeContext.muteTimeline
        let duration = Double(Self.frames) / Self.format.sampleRate
        harness.audio.handleMicBuffer(makeSpeech(level: 0.125),
                                      timing: .native(hostSeconds: 9, received: 9.01), writeContext: harness.writeContext)
        timeline.setMuted(true, clock: { 10 })
        timeline.setMuted(false, clock: { 12 })
        harness.audio.handleMicBuffer(makeSpeech(level: 0.75),
                                      timing: .native(hostSeconds: 9 + duration, received: 12.01), writeContext: harness.writeContext)
        harness.audio.handleMicBuffer(makeSpeech(level: 0.25),
                                      timing: .native(hostSeconds: 13, received: 13.01), writeContext: harness.writeContext)
        let levels: [Float] = [0.125, 0, 0.25]
        let expected = levels.flatMap { Array(repeating: $0, count: Int(Self.frames)) }
        XCTAssertEqual(try savedSamples(harness).map(abs), expected)
    }

    func testSubTickBoundaryOverlapClearsOnlyTheAmbiguousFrameWithMuteHistory() throws {
        let harness = try startRecording(root: try makeRoot())
        let timeline = harness.writeContext.muteTimeline
        timeline.setMuted(true, clock: { 8 })
        timeline.setMuted(false, clock: { 9 })
        let end = 10 + Double(Self.frames) / Self.format.sampleRate
        let speech = makeSpeech(level: 0.5)
        harness.audio.handleMicBuffer(speech, timing: .native(hostSeconds: 10, received: end),
                                      writeContext: harness.writeContext)
        harness.audio.handleMicBuffer(speech, timing: .native(hostSeconds: end.nextDown, received: 11),
                                      writeContext: harness.writeContext)
        var expected = Array(repeating: Float(0.5), count: 2 * Int(Self.frames))
        expected[Int(Self.frames)] = 0
        XCTAssertEqual(try savedSamples(harness).map(abs), expected)
    }

    func testMutedRouteChangeWithPacedPadAndConvertedFinishingTail() throws {
        // Identical runs with injected private speech versus silence must
        // match sample for sample, including resampler history after unmute.
        func run(privateLevel: Float) throws -> [Float] {
            let harness = try startRecording(root: try makeRoot())
            let audio = harness.audio
            let hal = PinnedMicrophoneCaptureTests.HAL()
            let capture = hal.makeCapture(deviceID: 41)
            let format = try capture.prepare()
            audio.pinnedMicrophoneCapture = capture
            try audio.startPinnedMeetingMicrophone(
                PreparedPinnedMeetingMicrophone(capture: capture, deviceID: 41, recordingFormat: format,
                                                recordingSnapshot: try XCTUnwrap(AudioRecordingFormatPolicy.snapshot(format))),
                writeContext: harness.writeContext, sessionGeneration: harness.writeContext.generation
            )
            capture.receiveForTesting(hal.buffer(frames: 480, value: 0.25), hostSeconds: 100, received: 100.01)
            capture.drainForTesting()
            hal.format = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!
            hal.now = 101
            try capture.switchDevice(to: 42)
            let timeline = harness.writeContext.muteTimeline
            timeline.setMuted(true, clock: { 101 })
            // Monotonic relative to the old route but before the new one began.
            capture.receiveForTesting(hal.buffer(frames: 480, value: privateLevel), hostSeconds: 100.5, received: 101.02)
            capture.receiveForTesting(hal.buffer(frames: 480, value: privateLevel), hostSeconds: 102, received: 102.02)
            timeline.setMuted(false, clock: { 102.02 })
            capture.drainForTesting() // One second of the 1.99 s pad is delivered.
            capture.receiveForTesting(hal.buffer(frames: 480, value: privateLevel), hostSeconds: 100.5, received: 102.02)
            capture.receiveForTesting(hal.buffer(frames: 480, value: 0.75), hostSeconds: 102.02, received: 102.04)
            audio.micAudioWriteBackpressure.beginFinishing(generation: harness.writeContext.generation)
            _ = audio.beginRecordingSessionGeneration()
            audio.isMeetingMicMuted = true // The successor must not silence the old tail.
            capture.finishAndDrain()
            return try savedSamples(harness)
        }
        let reference = try run(privateLevel: 0)
        XCTAssertEqual(try run(privateLevel: 0.5), reference)
        XCTAssertEqual(reference.first, 0.25)
        XCTAssertTrue(reference.count > 96_000)
        XCTAssertTrue(reference[480..<96_000].allSatisfy { $0 == 0 })
        XCTAssertGreaterThan(reference.last ?? 0, 0.5)
    }

    func testStopTailStaysMutedAndNextRecordingStartsUnmuted() throws {
        let harness = try startRecording(root: try makeRoot())
        let audio = harness.audio
        audio.handleMicBuffer(makeSpeech(level: 0.25), timing: .native(hostSeconds: 9, received: 10), writeContext: harness.writeContext)
        harness.writeContext.muteTimeline.setMuted(true, clock: { 10 })
        XCTAssertTrue(audio.isMeetingMicMuted)
        audio.micAudioWriteBackpressure.beginFinishing(generation: harness.writeContext.generation)
        _ = audio.beginRecordingSessionGeneration()
        audio.handleMicBuffer(makeSpeech(level: 0.5), timing: .native(hostSeconds: 8, received: 11), writeContext: harness.writeContext)
        let saved = try savedSamples(harness)
        XCTAssertEqual(saved.count, 2 * Int(Self.frames))
        XCTAssertEqual(saved.prefix(Int(Self.frames)).map(abs).max(), 0.25)
        XCTAssertEqual(saved.suffix(Int(Self.frames)).map(abs).max(), 0)
        audio.prepareForNewRecordingStart()
        XCTAssertFalse(audio.isMeetingMicMuted)
    }

    // MARK: - Clock drift between consecutive buffers

    /// One buffer of a synthetic capture stream: native start time, receipt
    /// time, and where its frames landed in the saved track.
    private struct StreamBuffer {
        let start: Double
        let received: Double
        let frames: Int
        let offset: Int
    }

    private static let muteAt = 5.0
    private static let unmuteAt = 6.0
    /// A buffer starting this long after unmute is wholly unmuted even with
    /// the widest drift seam (`MicCaptureContinuity.maximumDriftSeconds`).
    private static let wholeAfterUnmute = 6.001

    private func makeSpeech(level: Float, frames: Int) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        let samples = buffer.floatChannelData![0]
        for frame in 0..<frames {
            samples[frame] = frame.isMultiple(of: 2) ? level : -level
        }
        return buffer
    }

    /// Feeds a continuous stream whose every seam is `seam` seconds off the
    /// nominal end of the previous buffer: negative is a device clock a bit
    /// fast (overlap), positive a bit slow (gap). Each buffer arrives 20 ms
    /// after its last frame.
    @discardableResult
    private func feedStream(_ harness: Harness, frames: Int, seam: Double,
                            from start: Double, until stop: Double,
                            offset firstOffset: Int = 0) -> [StreamBuffer] {
        let duration = Double(frames) / Self.format.sampleRate
        var fed: [StreamBuffer] = []
        var next = start
        var offset = firstOffset
        while next < stop {
            let received = next + duration + 0.02
            harness.audio.handleMicBuffer(makeSpeech(level: 0.5, frames: frames),
                                          timing: .native(hostSeconds: next, received: received),
                                          writeContext: harness.writeContext)
            fed.append(StreamBuffer(start: next, received: received, frames: frames, offset: offset))
            offset += frames
            next += duration + seam
        }
        return fed
    }

    private func samples(of buffer: StreamBuffer, in saved: [Float]) -> ArraySlice<Float> {
        saved[buffer.offset..<(buffer.offset + buffer.frames)]
    }

    /// Mute at 5 s, unmute at 6 s, over a stream drifting by `seam` per buffer.
    private func assertDriftingStreamKeepsOnlyUnmutedAudio(
        frames: Int, seam: Double, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let harness = try startRecording(root: try makeRoot())
        harness.writeContext.muteTimeline.setMuted(true, clock: { Self.muteAt })
        harness.writeContext.muteTimeline.setMuted(false, clock: { Self.unmuteAt })
        let fed = feedStream(harness, frames: frames, seam: seam, from: 1, until: 8)
        let saved = try savedSamples(harness)
        guard saved.count == fed.reduce(0, { $0 + $1.frames }) else {
            return XCTFail("saved \(saved.count) frames, fed \(fed.reduce(0) { $0 + $1.frames })", file: file, line: line)
        }

        let rate = Self.format.sampleRate
        var mutedLeaks = 0, wholeAfterUnmute = 0, wholeBeforeMute = 0, lostAfterUnmute = 0, lostBeforeMute = 0
        for buffer in fed {
            let kept = samples(of: buffer, in: saved)
            for (index, sample) in kept.enumerated() {
                let time = buffer.start + Double(index) / rate
                if time >= Self.muteAt, time < Self.unmuteAt, sample != 0 { mutedLeaks += 1 }
            }
            let intact = kept.allSatisfy { abs($0) == 0.5 }
            if buffer.start >= Self.wholeAfterUnmute {
                wholeAfterUnmute += 1
                if !intact { lostAfterUnmute += 1 }
            } else if buffer.received < Self.muteAt {
                wholeBeforeMute += 1
                if !intact { lostBeforeMute += 1 }
            }
        }
        XCTAssertEqual(mutedLeaks, 0, "audio captured while muted must never survive", file: file, line: line)
        XCTAssertGreaterThan(wholeAfterUnmute, 0, file: file, line: line)
        XCTAssertEqual(lostAfterUnmute, 0, "speech after unmute must be kept despite drift", file: file, line: line)
        XCTAssertGreaterThan(wholeBeforeMute, 0, file: file, line: line)
        XCTAssertEqual(lostBeforeMute, 0, "speech before mute must be kept despite drift", file: file, line: line)
    }

    func testFastDeviceClockOverlapKeepsSpeechAfterUnmute() throws {
        for frames in [512, 4096] {
            for seam in [-5e-6, -50e-6] {
                try assertDriftingStreamKeepsOnlyUnmutedAudio(frames: frames, seam: seam)
            }
        }
    }

    func testSlowDeviceClockGapKeepsSpeechAfterUnmute() throws {
        for frames in [512, 4096] {
            for seam in [5e-6, 50e-6] {
                try assertDriftingStreamKeepsOnlyUnmutedAudio(frames: frames, seam: seam)
            }
        }
    }

    func testDriftingBufferStraddlingUnmuteIsSilentOverTheMutedPart() throws {
        // A buffer that straddles unmute arrives after it, so the capture-time
        // rule decides which frames survive: everything before unmute, widened
        // by the drift seam, is zero; speech after that is kept.
        let harness = try startRecording(root: try makeRoot())
        harness.writeContext.muteTimeline.setMuted(true, clock: { Self.muteAt })
        harness.writeContext.muteTimeline.setMuted(false, clock: { Self.unmuteAt })
        let frames = 4096
        let rate = Self.format.sampleRate
        let duration = Double(frames) / rate
        let seam = -50e-6
        let mutedStart = Self.unmuteAt - 1.5 * duration
        let straddleStart = mutedStart + duration + seam
        for start in [mutedStart, straddleStart] {
            harness.audio.handleMicBuffer(makeSpeech(level: 0.5, frames: frames),
                                          timing: .native(hostSeconds: start, received: start + duration + 0.02),
                                          writeContext: harness.writeContext)
        }
        let saved = try savedSamples(harness)
        XCTAssertTrue(saved[0..<frames].allSatisfy { $0 == 0 }, "received while muted")
        let straddle = Array(saved[frames..<(2 * frames)])
        let time = { (index: Int) in straddleStart + Double(index) / rate }
        let beforeUnmute = straddle.indices.filter { time($0) < Self.unmuteAt }
        let slackZone = straddle.indices.filter { time($0) >= Self.unmuteAt && time($0) < Self.unmuteAt + abs(seam) }
        let afterSlack = straddle.indices.filter { time($0) >= Self.unmuteAt + abs(seam) + 1 / rate }
        XCTAssertFalse(beforeUnmute.isEmpty)
        XCTAssertFalse(slackZone.isEmpty)
        XCTAssertTrue(beforeUnmute.allSatisfy { straddle[$0] == 0 }, "the muted part must be silent")
        XCTAssertTrue(slackZone.allSatisfy { straddle[$0] == 0 }, "the drift seam widens the muted part")
        XCTAssertTrue(afterSlack.allSatisfy { abs(straddle[$0]) == 0.5 }, "speech after unmute survives")
    }

    func testBackwardJumpBeyondDriftToleranceStillFailsClosed() throws {
        let harness = try startRecording(root: try makeRoot())
        harness.writeContext.muteTimeline.setMuted(true, clock: { Self.muteAt })
        harness.writeContext.muteTimeline.setMuted(false, clock: { Self.unmuteAt })
        let frames = 4096
        let duration = Double(frames) / Self.format.sampleRate
        let before = feedStream(harness, frames: frames, seam: -5e-6, from: 1, until: 7)
        let last = try XCTUnwrap(before.last)
        // A stamp 50 ms before the previous end: a replayed or stale buffer.
        let jumpStart = last.start + duration - 0.05
        let jumpReceived = last.received + duration
        harness.audio.handleMicBuffer(makeSpeech(level: 0.5, frames: frames),
                                      timing: .native(hostSeconds: jumpStart, received: jumpReceived),
                                      writeContext: harness.writeContext)
        let jump = StreamBuffer(start: jumpStart, received: jumpReceived, frames: frames,
                                offset: last.offset + frames)
        let after = feedStream(harness, frames: frames, seam: -5e-6, from: jumpStart + duration - 5e-6,
                               until: jumpStart + 1, offset: jump.offset + frames)
        let saved = try savedSamples(harness)
        guard let recoveredEnd = after.last.map({ $0.offset + $0.frames }), saved.count == recoveredEnd else {
            return XCTFail("saved \(saved.count) frames, fed more")
        }
        XCTAssertTrue(samples(of: last, in: saved).allSatisfy { abs($0) == 0.5 })
        XCTAssertTrue(samples(of: jump, in: saved).allSatisfy { $0 == 0 }, "a real regression must fail closed")
        let recovered = try XCTUnwrap(after.last)
        XCTAssertTrue(samples(of: recovered, in: saved).allSatisfy { abs($0) == 0.5 },
                      "once stamps pass the fence the stream is trusted again")
    }

    func testPinnedRecorderOverlappingDriftKeepsSpeechAfterUnmute() throws {
        let harness = try startRecording(root: try makeRoot())
        let audio = harness.audio
        let hal = PinnedMicrophoneCaptureTests.HAL()
        hal.now = 1
        let capture = hal.makeCapture(deviceID: 41, configuration: .init(padsGapsWithSilence: false))
        let format = try capture.prepare()
        audio.pinnedMicrophoneCapture = capture
        try audio.startPinnedMeetingMicrophone(
            PreparedPinnedMeetingMicrophone(capture: capture, deviceID: 41, recordingFormat: format,
                                            recordingSnapshot: try XCTUnwrap(AudioRecordingFormatPolicy.snapshot(format))),
            writeContext: harness.writeContext, sessionGeneration: harness.writeContext.generation
        )
        defer { capture.stop() }
        harness.writeContext.muteTimeline.setMuted(true, clock: { Self.muteAt })
        harness.writeContext.muteTimeline.setMuted(false, clock: { Self.unmuteAt })
        let frames = 480
        let duration = Double(frames) / format.sampleRate
        var starts: [Double] = []
        var next = 4.0
        while next < 7 {
            capture.receiveForTesting(hal.buffer(frames: AVAudioFrameCount(frames), value: 0.5),
                                      hostSeconds: next, received: next + duration + 0.02)
            capture.drainForTesting()
            starts.append(next)
            next += duration - 50e-6
        }
        let saved = try savedSamples(harness)
        guard saved.count == starts.count * frames else {
            return XCTFail("saved \(saved.count) frames, fed \(starts.count * frames)")
        }
        for (index, start) in starts.enumerated() {
            let kept = saved[(index * frames)..<((index + 1) * frames)]
            if start >= Self.wholeAfterUnmute {
                XCTAssertTrue(kept.allSatisfy { $0 == 0.5 }, "pinned speech after unmute must survive drift")
            } else if start >= Self.muteAt, start + duration <= Self.unmuteAt {
                XCTAssertTrue(kept.allSatisfy { $0 == 0 })
            }
        }
    }

    func testGateDoesNotLookLikeASilentMic() async throws {
        let harness = try startRecording(root: try makeRoot())
        let audio = harness.audio
        audio.isMicGatedForBorrowedDictation = true
        for _ in 0..<4 {
            audio.handleMicBuffer(makeSpeech(level: 0.5), writeContext: harness.writeContext)
        }
        _ = try savedSamples(harness)

        // The meter and watchdog keep seeing a live mic, so the silent-mic
        // warning and the watchdog's no-buffer recovery don't fire.
        XCTAssertEqual(audio.micBufferCount, 4)
        XCTAssertGreaterThan(audio.lastBufferTime, 0)
        let peaks = audio.signalDiagnosticsSnapshot
        XCTAssertEqual(peaks.micRawPeak, 0.5, accuracy: 0.0001)
        XCTAssertEqual(peaks.micProcessedPeak, 0.5, accuracy: 0.0001, "Signal health reads the real mic, not the gated track")
    }
}

// Older synthetic audio fixtures model a known, completed native buffer.
extension Audio {
    func handleMicBuffer(_ buffer: AVAudioPCMBuffer, writeContext: MicPCMWriteContext) {
        handleMicBuffer(buffer, timing: .native(hostSeconds: 1), writeContext: writeContext)
    }
}

extension MicPCMWriteContext {
    init(generation: UInt64, monoFormat: AVAudioFormat, inputChannelCount: AVAudioChannelCount) {
        self.init(generation: generation, muteTimeline: MeetingMicMuteTimeline(),
                  monoFormat: monoFormat, inputChannelCount: inputChannelCount)
    }
}
