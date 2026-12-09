import XCTest
import AVFoundation
@testable import TranscriptedCore

/// Promise: the low-speech skip's waveform scan finds quiet, continuous or
/// compressed speech wherever it sits in a track, even when the noise around
/// it changes, and finds nothing in room tone, a quiet fan or digital
/// silence. Any doubt about the file (it won't open, it's empty, a read
/// fails, stalls or ends short) returns nil, which keeps the meeting. A track
/// over the scan limit is not read past its header.
final class LowSpeechSkipScannerTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LowSpeechSkipScannerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: Signals (fixed seeds, so every run is identical)

    private let rate: Double = 16_000

    /// White noise from a fixed seed, `rms` loud.
    private func noise(seconds: Double, rms: Float, seed: UInt32, rate: Double = 16_000) -> [Float] {
        var state = seed
        let amplitude = rms * Float(3).squareRoot() * 2
        return (0..<Int(seconds * rate)).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return (Float(state >> 8) / Float(1 << 24) - 0.5) * amplitude
        }
    }

    /// The pipeline tests' room tone: about 0.00115 RMS, under every speech threshold.
    private func roomTone(_ seconds: Double) -> [Float] {
        noise(seconds: seconds, rms: 0.00115, seed: 0x2545_F491)
    }

    /// A quieter room, as a good mic hears it: about 0.0003 RMS.
    private func quietRoomTone(_ seconds: Double) -> [Float] {
        noise(seconds: seconds, rms: 0.0003, seed: 0x0BAD_F00D)
    }

    /// A steady fan: flat noise, louder than the room tone but under 0.003.
    private func fan(_ seconds: Double) -> [Float] {
        noise(seconds: seconds, rms: 0.002, seed: 0x1234_5678)
    }

    /// A voice-like tone whose loudness swings between `low` and 1 (times
    /// `level`) four times a second, never reaching zero.
    private func voice(_ seconds: Double, level: Float, low: Double = 0.1, rate: Double = 16_000) -> [Float] {
        let middle = (1 + low) / 2
        let swing = (1 - low) / 2
        return (0..<Int(seconds * rate)).map { index in
            let t = Double(index) / rate
            return level * Float((middle + swing * sin(2 * .pi * 4 * t)) * sin(2 * .pi * 180 * t))
        }
    }

    private func mixed(_ a: [Float], _ b: [Float]) -> [Float] {
        zip(a, b).map { $0 + $1 }
    }

    private func write(_ channels: [[Float]], rate: Double = 16_000, name: String = "track.wav") throws -> URL {
        let url = directory.appendingPathComponent(name)
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: AVAudioChannelCount(channels.count), interleaved: false
        ))
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let count = channels[0].count
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
        buffer.frameLength = AVAudioFrameCount(count)
        for (channel, samples) in channels.enumerated() {
            let destination = try XCTUnwrap(buffer.floatChannelData?[channel])
            samples.withUnsafeBufferPointer { destination.update(from: $0.baseAddress!, count: count) }
        }
        try file.write(from: buffer)
        return url
    }

    private func speechSeconds(_ samples: [Float], file: StaticString = #filePath, line: UInt = #line) throws -> TimeInterval {
        let url = try write([samples])
        let scan = try XCTUnwrap(SpeechLikeTrackScanner.scan(url: url, maximumDuration: 3_600), file: file, line: line)
        return LowSpeechSkipGate.speechSeconds(ofSpans: scan.spans, bridgingPausesUpTo: LowSpeechSkipGate.bridgedPause)
    }

    // MARK: Nothing to hear

    func testLowSpeechSkipScanHearsNothingInAMinuteOfRoomTone() throws {
        XCTAssertEqual(try speechSeconds(roomTone(60)), 0)
    }

    func testLowSpeechSkipScanHearsNothingInAQuietSteadyFan() throws {
        XCTAssertEqual(try speechSeconds(fan(120)), 0)
    }

    func testLowSpeechSkipScanHearsNothingInRoomToneAfterDigitalSilence() throws {
        // The mic opened 6 s late: zeros, then room tone. The zeros must not
        // pull the floor down and make the room tone look like talk.
        let samples = [Float](repeating: 0, count: Int(6 * rate)) + roomTone(54)
        XCTAssertEqual(try speechSeconds(samples), 0)
    }

    func testLowSpeechSkipScanHearsOnlyTheTalkInTenSecondsOfTalkThenRoomTone() throws {
        let seconds = try speechSeconds(mixed(voice(10, level: 0.05), roomTone(10)) + roomTone(50))
        XCTAssertEqual(seconds, 10, accuracy: 1)
    }

    // MARK: Speech the old whole-track floor missed

    func testLowSpeechSkipScanHearsQuietSpeechOverRoomTone() throws {
        // A quiet voice (peaks about 0.0037 RMS) over room tone (0.00115).
        let samples = mixed(voice(40, level: 0.005), roomTone(40)) + roomTone(20)
        XCTAssertGreaterThanOrEqual(try speechSeconds(samples), 36)
    }

    func testLowSpeechSkipScanHearsSoftSpeechInAQuietRoom() throws {
        // Softer talk (peaks about 0.0014 RMS, under the steady level) in a
        // quieter room (about 0.0003 RMS): only its rise over the pauses shows.
        let samples = mixed(voice(40, level: 0.002), quietRoomTone(40)) + quietRoomTone(20)
        XCTAssertGreaterThanOrEqual(try speechSeconds(samples), 36)
    }

    func testLowSpeechSkipScanHearsQuietSpeechBeforeALongFan() throws {
        // 40 s of soft talk in a quiet room, then a fan runs for 500 s: most
        // of the track is fan, louder than the talk's peaks, which must not
        // raise the bar for the talk. Only the window where the two meet may
        // count some fan.
        let samples = mixed(voice(40, level: 0.003), quietRoomTone(40)) + fan(500)
        let seconds = try speechSeconds(samples)
        XCTAssertGreaterThanOrEqual(seconds, 36, "the talk is heard")
        XCTAssertLessThan(seconds, 90, "the fan after that window is not")
    }

    func testLowSpeechSkipScanHearsContinuousCompressedSpeech() throws {
        // Compressed call audio: loudness only swings between 0.6 and 1, with
        // no pauses, so no frame stands far over its neighbors.
        let samples = mixed(voice(40, level: 0.02, low: 0.6), roomTone(40)) + roomTone(5)
        XCTAssertGreaterThanOrEqual(try speechSeconds(samples), 38)
    }

    func testLowSpeechSkipScanReadsA48kHzStereoTrackAtItsOwnRate() throws {
        let rate48k: Double = 48_000
        let talk = voice(10, level: 0.05, rate: rate48k) + [Float](repeating: 0, count: Int(50 * rate48k))
        let hiss = noise(seconds: 60, rms: 0.00115, seed: 7, rate: rate48k)
        let url = try write([mixed(talk, hiss), hiss], rate: rate48k)
        let scan = try XCTUnwrap(SpeechLikeTrackScanner.scan(url: url, maximumDuration: 3_600))
        XCTAssertEqual(scan.duration, 60, accuracy: 0.001)
        let seconds = LowSpeechSkipGate.speechSeconds(ofSpans: scan.spans, bridgingPausesUpTo: LowSpeechSkipGate.bridgedPause)
        XCTAssertEqual(seconds, 10, accuracy: 1)
    }

    // MARK: Any doubt keeps

    func testLowSpeechSkipScanCannotReadAFileThatIsNotAudio() throws {
        let url = directory.appendingPathComponent("garbage.wav")
        try Data(repeating: 7, count: 4_096).write(to: url)
        XCTAssertNil(SpeechLikeTrackScanner.scan(url: url, maximumDuration: 3_600))
        XCTAssertNil(SpeechLikeTrackScanner.scan(url: directory.appendingPathComponent("missing.wav"), maximumDuration: 3_600))
    }

    func testLowSpeechSkipScanCannotReadAnEmptyTrack() throws {
        let url = directory.appendingPathComponent("empty.wav")
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false))
        _ = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        XCTAssertNil(SpeechLikeTrackScanner.scan(url: url, maximumDuration: 3_600))
    }

    func testLowSpeechSkipScanCannotReadATrackThatEndsShortOfItsLength() throws {
        // The file says 90 s but only 60 s come back.
        let file = try AVAudioFile(forReading: write([roomTone(60)]))
        XCTAssertNil(SpeechLikeTrackScanner.scan(
            BrokenScanSource(file, claimedLength: file.length + Int64(30 * rate)),
            maximumDuration: 3_600
        ))
    }

    func testLowSpeechSkipScanCannotReadATrackWhoseReadStalls() throws {
        let file = try AVAudioFile(forReading: write([roomTone(60)]))
        XCTAssertNil(SpeechLikeTrackScanner.scan(BrokenScanSource(file, stallAfterReads: 1), maximumDuration: 3_600))
    }

    func testLowSpeechSkipScanCannotReadATrackWhoseReadFails() throws {
        let file = try AVAudioFile(forReading: write([roomTone(60)]))
        XCTAssertNil(SpeechLikeTrackScanner.scan(BrokenScanSource(file, failAfterReads: 1), maximumDuration: 3_600))
    }

    func testLowSpeechSkipScanReadsNothingOfATrackOverTheLimit() throws {
        // A 70 s track against a 60 s limit: its length comes back, and not
        // one read happens (every read would fail).
        let file = try AVAudioFile(forReading: write([roomTone(70)]))
        let source = BrokenScanSource(file, failAfterReads: 0)
        let scan = try XCTUnwrap(SpeechLikeTrackScanner.scan(source, maximumDuration: 60))
        XCTAssertEqual(scan.duration, 70, accuracy: 0.001)
        XCTAssertEqual(source.reads, 0)
    }
}

/// A real file whose reads go wrong on cue.
private final class BrokenScanSource: SpeechLikeScanSource {
    private let file: AVAudioFile
    private let claimedLength: AVAudioFramePosition?
    private let stallAfterReads: Int?
    private let failAfterReads: Int?
    private(set) var reads = 0

    init(_ file: AVAudioFile, claimedLength: AVAudioFramePosition? = nil, stallAfterReads: Int? = nil, failAfterReads: Int? = nil) {
        self.file = file
        self.claimedLength = claimedLength
        self.stallAfterReads = stallAfterReads
        self.failAfterReads = failAfterReads
    }

    var length: AVAudioFramePosition { claimedLength ?? file.length }
    var processingFormat: AVAudioFormat { file.processingFormat }

    func read(into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount) throws {
        defer { reads += 1 }
        if let failAfterReads, reads >= failAfterReads {
            throw NSError(domain: "BrokenScanSource", code: 1)
        }
        if let stallAfterReads, reads >= stallAfterReads {
            buffer.frameLength = 0
            return
        }
        try file.read(into: buffer, frameCount: frameCount)
    }
}
