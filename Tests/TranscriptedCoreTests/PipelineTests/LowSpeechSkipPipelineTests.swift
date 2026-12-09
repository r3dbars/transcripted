import XCTest
import Combine
import AVFoundation
import FluidAudio
@testable import TranscriptedCore

/// Promise: a live meeting started with a speech minimum is dropped when it
/// holds less speech than that AND its capture and transcription were clean.
/// A dropped meeting leaves no Markdown, retained audio, failed row, scratch
/// audio or voice profile. Any sign a short total came from a broken track
/// (a failed mic, a missing call track, capture gaps, dropped speech, a
/// wordless track that still sounds like speech) keeps the meeting exactly
/// as before. Without a minimum, and on a retry, nothing is ever skipped.
@available(macOS 14.0, *)
@MainActor
extension TranscriptionTaskManagerMetadataTests {
    private struct LowSpeechFixture {
        let manager: TranscriptionTaskManager
        let mic: URL?
        let system: URL?
        let transcripts: URL
        let retained: URL
    }

    private enum LowSpeechTrackSound {
        /// A constant level: real signal, nothing that rises and falls like a voice.
        case steady
        /// Bursts of tone with pauses: reads as speech-like.
        case speechLike
    }

    private func lowSpeechFixture(
        mic: LowSpeechTrackSound? = .steady,
        system: LowSpeechTrackSound? = .steady,
        duration: TimeInterval = 3,
        speechToText: (any SpeechToTextEngine)? = nil,
        diarizedSegments: [SpeakerSegment]? = nil
    ) throws -> LowSpeechFixture {
        let retained = tempDirectory
            .appendingPathComponent("transcripts", isDirectory: true)
            .appendingPathComponent("audio", isDirectory: true)
        let manager = makeManager(
            speechToText: speechToText ?? MetadataStubSpeechToTextEngine(
                transcript: "A few quick words.",
                micTranscript: "Hello from the room."
            ),
            diarization: MetadataStubDiarizationEngine(segments: diarizedSegments ?? singleSpeakerSegments(duration: 3)),
            retainedAudioDirectory: retained
        )
        let scratch = tempDirectory.appendingPathComponent("audio")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        func track(_ sound: LowSpeechTrackSound?, name: String) throws -> URL? {
            guard let sound else { return nil }
            let url = scratch.appendingPathComponent(name)
            switch sound {
            case .steady:
                try writeMonoWAV(to: url, duration: duration)
            case .speechLike:
                try writeLowSpeechSamples(lowSpeechBursts(seconds: duration), to: url)
            }
            return url
        }
        return LowSpeechFixture(
            manager: manager,
            mic: try track(mic, name: "live-mic.wav"),
            system: try track(system, name: "live-system.wav"),
            transcripts: tempDirectory.appendingPathComponent("transcripts"),
            retained: retained
        )
    }

    private func lowSpeechBursts(seconds: Double, sampleRate: Double = 16_000) -> [Float] {
        let count = Int(seconds * sampleRate)
        return (0..<count).map { index in
            let t = Double(index) / sampleRate
            // 200 ms of tone, 200 ms of quiet, repeating.
            let on = Int(t / 0.2) % 2 == 0
            return on ? Float(0.05 * sin(2 * .pi * 220 * t)) : 0
        }
    }

    private func writeLowSpeechSamples(_ samples: [Float], to url: URL, sampleRate: Double = 16_000) throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false
        ))
        let file = try AVAudioFile(
            forWriting: url, settings: format.settings, commonFormat: format.commonFormat, interleaved: false
        )
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let channel = buffer.floatChannelData?[0] {
            for (index, sample) in samples.enumerated() { channel[index] = sample }
        }
        try file.write(from: buffer)
    }

    private func savedMarkdown(in folder: URL) -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return items.filter { $0.pathExtension == "md" }
    }

    private func start(
        _ fixture: LowSpeechFixture,
        healthInfo: RecordingHealthInfo? = nil,
        minimum: TimeInterval? = 30
    ) {
        fixture.manager.startTranscription(
            micURL: fixture.mic,
            systemURL: fixture.system,
            outputFolder: fixture.transcripts,
            healthInfo: healthInfo,
            sessionLength: 60,
            minimumSpeechSeconds: minimum
        )
    }

    private func assertSkipped(_ fixture: LowSpeechFixture, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(fixture.manager.displayStatus, .skippedLowSpeech, file: file, line: line)
        XCTAssertTrue(savedMarkdown(in: fixture.transcripts).isEmpty, "no Markdown for a skipped meeting", file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.retained.path), "no retained audio", file: file, line: line)
        for url in [fixture.mic, fixture.system].compactMap({ $0 }) {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "scratch audio is cleaned up", file: file, line: line)
        }
        XCTAssertTrue(fixture.manager.failedTranscriptionManager.failedTranscriptions.isEmpty, "a skip is not a failure", file: file, line: line)
        XCTAssertNil(fixture.manager.lastFailureDiagnosticMessage, file: file, line: line)
        XCTAssertNil(fixture.manager.speakerNamingRequest, "nobody names voices from a skipped meeting", file: file, line: line)
        XCTAssertTrue(
            fixture.manager.transcription.speakerDB.allSpeakers().isEmpty,
            "a skipped meeting writes no voice profile", file: file, line: line
        )
    }

    private func assertSaved(_ fixture: LowSpeechFixture, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNotEqual(fixture.manager.displayStatus, .skippedLowSpeech, file: file, line: line)
        XCTAssertEqual(savedMarkdown(in: fixture.transcripts).count, 1, "the meeting is saved", file: file, line: line)
    }

    // MARK: Skipped

    func testLowSpeechSkipDropsACleanShortCall() async throws {
        let fixture = try lowSpeechFixture()
        start(fixture)
        try await waitUntil { fixture.manager.activeCount == 0 && fixture.manager.displayStatus == .skippedLowSpeech }

        assertSkipped(fixture)
        XCTAssertEqual(fixture.manager.lastLowSpeechSkipMinimumSeconds, 30, "the pill shows the minimum Core used")
    }

    func testLowSpeechSkipDropsAShortMicOnlyByChoiceMeeting() async throws {
        let fixture = try lowSpeechFixture(system: nil)
        start(fixture, healthInfo: RecordingHealthInfo.perfect.markingSystemAudioSkippedByChoice())
        try await waitUntil { fixture.manager.activeCount == 0 && fixture.manager.displayStatus == .skippedLowSpeech }

        assertSkipped(fixture)
    }

    func testLowSpeechSkipDropsACleanMeetingWithNoSpeechAtAll() async throws {
        let fixture = try lowSpeechFixture(
            speechToText: MetadataStubSpeechToTextEngine(transcript: ""),
            diarizedSegments: []
        )
        start(fixture)
        try await waitUntil { fixture.manager.activeCount == 0 && fixture.manager.displayStatus == .skippedLowSpeech }

        assertSkipped(fixture)
    }

    // MARK: Kept

    func testLowSpeechSkipSwitchOffKeepsTheSameShortMeeting() async throws {
        let fixture = try lowSpeechFixture()
        start(fixture, minimum: nil)
        try await waitUntil { fixture.manager.activeCount == 0 }

        assertSaved(fixture)
    }

    func testLowSpeechSkipKeepsAMeetingWithEnoughSpeech() async throws {
        let fixture = try lowSpeechFixture()
        start(fixture, minimum: 2)
        try await waitUntil { fixture.manager.activeCount == 0 }

        assertSaved(fixture)
    }

    func testLowSpeechSkipKeepsAMeetingWhoseMicTranscriptionFailed() async throws {
        let fixture = try lowSpeechFixture(speechToText: LowSpeechMicFailingSpeechToTextEngine(transcript: "A few quick words."))
        start(fixture)
        try await waitUntil { fixture.manager.activeCount == 0 }

        assertSaved(fixture)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.retained.path), "the mic audio is kept for a retry")
    }

    func testLowSpeechSkipKeepsAMicOnlyMeetingWhoseCallAudioWasLost() async throws {
        let fixture = try lowSpeechFixture(system: nil)
        start(fixture, healthInfo: nil)
        try await waitUntil { fixture.manager.activeCount == 0 }

        assertSaved(fixture)
    }

    func testLowSpeechSkipKeepsAMeetingWithCaptureGaps() async throws {
        let fixture = try lowSpeechFixture()
        let gappy = RecordingHealthInfo(captureQuality: .good, audioGaps: 2, deviceSwitches: 0, gapDescriptions: [])
        start(fixture, healthInfo: gappy)
        try await waitUntil { fixture.manager.activeCount == 0 }

        assertSaved(fixture)
    }

    func testLowSpeechSkipKeepsAMeetingWithDroppedSpeech() async throws {
        let fixture = try lowSpeechFixture(duration: 8, diarizedSegments: [
            SpeakerSegment(speakerId: 1, startTime: 0, endTime: 3, embedding: [Float](repeating: 0.42, count: 256), qualityScore: 0.95),
            // Under a second: too short for STT, so Phase 1 drops it.
            SpeakerSegment(speakerId: 1, startTime: 6, endTime: 6.5, embedding: [Float](repeating: 0.42, count: 256), qualityScore: 0.95)
        ])
        start(fixture)
        try await waitUntil { fixture.manager.activeCount == 0 }

        assertSaved(fixture)
    }

    func testLowSpeechSkipKeepsQuietCallSpeechTheDiarizerMissed() async throws {
        // The mic has words, so Phase 1 never sweeps the call track again.
        let fixture = try lowSpeechFixture(system: .speechLike, diarizedSegments: [])
        start(fixture)
        try await waitUntil { fixture.manager.activeCount == 0 }

        assertSaved(fixture)
    }

    func testLowSpeechSkipDropsTheSameMeetingWhenTheCallTrackIsQuiet() async throws {
        // Control for the test above: same shape, call track with no speech-like sound.
        let fixture = try lowSpeechFixture(system: .steady, diarizedSegments: [])
        start(fixture)
        try await waitUntil { fixture.manager.activeCount == 0 && fixture.manager.displayStatus == .skippedLowSpeech }

        assertSkipped(fixture)
    }

    func testLowSpeechSkipKeepsAWordlessMeetingThatSoundsLikeSpeech() async throws {
        let fixture = try lowSpeechFixture(
            system: .speechLike,
            speechToText: MetadataStubSpeechToTextEngine(transcript: ""),
            diarizedSegments: []
        )
        start(fixture)
        try await waitUntil { fixture.manager.activeCount == 0 }

        XCTAssertNotEqual(fixture.manager.displayStatus, .skippedLowSpeech)
        XCTAssertEqual(
            fixture.manager.failedTranscriptionManager.failedTranscriptions.count, 1,
            "it stays a retryable failed row with its audio"
        )
    }

    func testLowSpeechSkipNeverAppliesToARetryOfACancelledMeeting() async throws {
        let speech = BlockingMetadataStubSpeechToTextEngine(transcript: "A few quick words.")
        defer { speech.release() }
        let fixture = try lowSpeechFixture(speechToText: speech)
        start(fixture)
        let producer = fixture.manager.activeTasks.values.first
        try await waitUntil { speech.didStart }
        fixture.manager.cancelAll(recordedAudioRetryMessage: "Transcription cancelled")
        speech.release()
        await producer?.value
        try await waitUntil { fixture.manager.activeTasks.isEmpty && fixture.manager.activeCount == 0 }
        await fixture.manager.beginWaitingForScheduledFailedAudioArchives().wait()
        let row = try XCTUnwrap(fixture.manager.failedTranscriptionManager.failedTranscriptions.first)

        let retried = await fixture.manager.retryFailedTranscription(failedId: row.id, outputFolder: fixture.transcripts)

        XCTAssertTrue(retried)
        assertSaved(fixture)
    }

    // MARK: A skip is final once its audio is being deleted

    func testLowSpeechSkipCancelWhileDeletingLeavesNoRetryRowAndNoSkipPill() async throws {
        let fixture = try lowSpeechFixture()
        let manager = fixture.manager
        manager.lowSpeechDiscardWillDeleteObserver = { [weak manager] in
            manager?.cancelAll(recordedAudioRetryMessage: "Transcription cancelled")
        }
        start(fixture)
        let producer = manager.activeTasks.values.first
        await producer?.value
        try await waitUntil { manager.activeTasks.isEmpty && manager.activeCount == 0 }
        await manager.beginWaitingForScheduledFailedAudioArchives().wait()

        XCTAssertTrue(manager.failedTranscriptionManager.failedTranscriptions.isEmpty, "no retry row for audio being deleted")
        XCTAssertNotEqual(manager.displayStatus, .skippedLowSpeech, "a cancel wins over the skip pill")
        XCTAssertTrue(savedMarkdown(in: fixture.transcripts).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.retained.path), "nothing is archived")
        for url in [fixture.mic, fixture.system].compactMap({ $0 }) {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "scratch audio is still cleaned up")
        }
    }

    func testLowSpeechSkipQuitWhileDeletingPreservesNothing() async throws {
        let fixture = try lowSpeechFixture()
        let manager = fixture.manager
        var preserved: Int?
        manager.lowSpeechDiscardWillDeleteObserver = { [weak manager] in
            preserved = manager?.preserveActiveTranscriptionsForShutdown(errorMessage: "Meeting saved before quit. Audio is safe")
        }
        start(fixture)
        let producer = manager.activeTasks.values.first
        await producer?.value
        try await waitUntil { manager.activeCount == 0 }
        await manager.beginWaitingForScheduledFailedAudioArchives().wait()

        XCTAssertEqual(preserved, 0, "quit has no audio to save for a meeting already being skipped")
        XCTAssertTrue(manager.failedTranscriptionManager.failedTranscriptions.isEmpty, "no 'audio is safe' row over deleted files")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.retained.path))
    }

    // MARK: Speech STT returned no words for keeps the meeting

    /// Five 2-second turns, far enough apart that none merge.
    private func lowSpeechSpacedTurns() -> [SpeakerSegment] {
        (0..<5).map { turn in
            let start = Double(turn) * 6
            return SpeakerSegment(
                speakerId: 1, startTime: start, endTime: start + 2,
                embedding: [Float](repeating: 0.42, count: 256), qualityScore: 0.95
            )
        }
    }

    func testLowSpeechSkipKeepsACallWhoseSpeechSTTMostlyMissed() async throws {
        // The diarizer hears five call turns; STT reads one word and nothing
        // for the other four. That one word must not make the meeting look short.
        let fixture = try lowSpeechFixture(
            duration: 28,
            speechToText: LowSpeechPartialMissSpeechToTextEngine(system: ["Okay."], mic: ["Hello from the room."], micFallback: "Hello from the room."),
            diarizedSegments: lowSpeechSpacedTurns()
        )
        start(fixture)
        try await waitUntil { fixture.manager.activeCount == 0 }

        assertSaved(fixture)
    }

    func testLowSpeechSkipKeepsASplitMicMeetingWhoseSpeechSTTMostlyMissed() async throws {
        let fixture = try lowSpeechFixture(
            system: nil,
            duration: 28,
            speechToText: LowSpeechPartialMissSpeechToTextEngine(system: [], mic: ["Yeah."]),
            diarizedSegments: lowSpeechSpacedTurns()
        )
        fixture.manager.startTranscription(
            micURL: fixture.mic,
            systemURL: nil,
            outputFolder: fixture.transcripts,
            healthInfo: RecordingHealthInfo.perfect.markingSystemAudioSkippedByChoice(),
            splitLocalSpeakers: true,
            sessionLength: 60,
            minimumSpeechSeconds: 30
        )
        try await waitUntil { fixture.manager.activeCount == 0 }

        assertSaved(fixture)
    }

    func testLowSpeechSkipKeepsAMicWhoseSpokenPiecesSTTMostlyMissed() async throws {
        // Default mic mode cuts on silence: four 2-second stretches of
        // voice-like sound, one read as a word, three as nothing.
        let fixture = try lowSpeechFixture(
            duration: 20,
            speechToText: LowSpeechPartialMissSpeechToTextEngine(system: [], mic: ["Yeah."]),
            diarizedSegments: []
        )
        let mic = try XCTUnwrap(fixture.mic)
        let voice = lowSpeechBursts(seconds: 2)
        let pause = [Float](repeating: 0, count: 3 * 16_000)
        try writeLowSpeechSamples(pause + voice + pause + voice + pause + voice + pause + voice + pause, to: mic)
        start(fixture)
        try await waitUntil { fixture.manager.activeCount == 0 }

        assertSaved(fixture)
    }
}

/// Reads the given words, in order, for each source, then nothing (or the
/// fallback): STT that heard speech but missed most of it.
@available(macOS 14.0, *)
@MainActor
final class LowSpeechPartialMissSpeechToTextEngine: SpeechToTextEngine {
    nonisolated let objectWillChange = ObservableObjectPublisher()
    var isReady = true
    private var system: [String]
    private var mic: [String]
    private let micFallback: String

    init(system: [String], mic: [String], micFallback: String = "") {
        self.system = system
        self.mic = mic
        self.micFallback = micFallback
    }

    func initialize() async {
        isReady = true
    }

    func transcribeSegment(samples: [Float], source: AudioSource) async throws -> String {
        if source == .microphone {
            return mic.isEmpty ? micFallback : mic.removeFirst()
        }
        return system.isEmpty ? "" : system.removeFirst()
    }

    func cleanup() {
        isReady = false
    }
}

/// Speaks on the call track but throws for the mic, the way a mic diarizer or
/// STT failure does. Phase 1 then keeps the call words and marks the mic unusable.
@available(macOS 14.0, *)
@MainActor
final class LowSpeechMicFailingSpeechToTextEngine: SpeechToTextEngine {
    nonisolated let objectWillChange = ObservableObjectPublisher()
    var isReady = true
    private let transcript: String

    init(transcript: String) {
        self.transcript = transcript
    }

    func initialize() async {
        isReady = true
    }

    func transcribeSegment(samples: [Float], source: AudioSource) async throws -> String {
        if source == .microphone {
            throw NSError(domain: "LowSpeechTest", code: 1)
        }
        return transcript
    }

    func cleanup() {
        isReady = false
    }
}
