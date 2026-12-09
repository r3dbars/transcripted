import XCTest
import Combine
import AVFoundation
import FluidAudio
@testable import TranscriptedCore

/// Promise: a live meeting started with a speech minimum is dropped when the
/// speech its audio showed (not the words STT read) is under that, a scan of
/// each track's waveform agrees, AND its capture was clean. STT reading little or nothing never causes a skip.
/// A dropped meeting leaves no Markdown, retained audio, failed row, scratch
/// audio or voice profile. Any sign a short total came from a broken track
/// (a failed mic, a missing call track, capture gaps, dropped speech, a track
/// with no detected speech that still sounds like speech) keeps the meeting
/// exactly as before. Without a minimum, and on a retry, nothing is ever skipped.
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
        // 40 s of speech-like sound on the call that no pass reads a word in.
        // The mic is room tone, so the call's sound alone decides.
        let fixture = try lowSpeechFixture(
            system: .speechLike,
            duration: 40,
            speechToText: MetadataStubSpeechToTextEngine(transcript: ""),
            diarizedSegments: []
        )
        try writeLowSpeechSamples(lowSpeechRoomTone(seconds: 40), to: try XCTUnwrap(fixture.mic))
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
        var askedToSaveAudio: Bool?
        manager.lowSpeechDiscardWillDeleteObserver = { [weak manager] in
            askedToSaveAudio = manager?.hasActiveTranscriptionWorkRequiringQuitConfirmation
            preserved = manager?.preserveActiveTranscriptionsForShutdown(errorMessage: "Meeting saved before quit. Audio is safe")
        }
        start(fixture)
        let producer = manager.activeTasks.values.first
        await producer?.value
        try await waitUntil { manager.activeCount == 0 }
        await manager.beginWaitingForScheduledFailedAudioArchives().wait()

        XCTAssertEqual(askedToSaveAudio, false, "no 'Save Audio & Quit' prompt for audio already being deleted")
        XCTAssertEqual(preserved, 0, "quit has no audio to save for a meeting already being skipped")
        XCTAssertNotEqual(manager.displayStatus, .skippedLowSpeech, "a quit wins over the skip pill")
        XCTAssertTrue(manager.activeTasks.isEmpty)
        XCTAssertTrue(manager.failedTranscriptionManager.failedTranscriptions.isEmpty, "no 'audio is safe' row over deleted files")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.retained.path))
        for url in [fixture.mic, fixture.system].compactMap({ $0 }) {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "scratch audio is still cleaned up")
        }
    }

    // MARK: Speech is measured from the audio, never from STT

    /// Quiet room tone: faint noise that never rises and falls like a voice,
    /// under every speech threshold. Fixed seed, so every run is identical.
    private func lowSpeechRoomTone(seconds: Double) -> [Float] {
        var state: UInt32 = 0x2545_F491
        return (0..<Int(seconds * 16_000)).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return (Float(state >> 8) / Float(1 << 24) - 0.5) * 0.004
        }
    }

    /// Voice-like sound with no digital silence inside it: a tone whose
    /// loudness rises and falls four times a second but never reaches zero.
    private func lowSpeechVoice(seconds: Double, level: Float) -> [Float] {
        (0..<Int(seconds * 16_000)).map { index in
            let t = Double(index) / 16_000
            return level * Float((0.55 + 0.45 * sin(2 * .pi * 4 * t)) * sin(2 * .pi * 180 * t))
        }
    }

    private func silence(_ seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * 16_000))
    }

    /// A call track where the other side says one 2 s thing, then is silent.
    private func lowSpeechOneWordCall(seconds: Double) -> [Float] {
        lowSpeechVoice(seconds: 2, level: 0.05) + silence(seconds - 2)
    }

    /// Two sounds at once, sample by sample (the shorter one sets the length).
    private func lowSpeechMixed(_ a: [Float], _ b: [Float]) -> [Float] {
        zip(a, b).map { $0 + $1 }
    }

    /// A steady fan: flat noise louder than the room tone (about 0.002 RMS)
    /// but under the mic's 0.003 speech threshold. Fixed seed.
    private func lowSpeechFan(seconds: Double) -> [Float] {
        var state: UInt32 = 0x1234_5678
        return (0..<Int(seconds * 16_000)).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return (Float(state >> 8) / Float(1 << 24) - 0.5) * 0.0069
        }
    }

    /// `count` turns of `length` seconds, starting every `every` seconds.
    private func lowSpeechTurns(_ count: Int, length: Double, every: Double) -> [SpeakerSegment] {
        (0..<count).map { turn in
            let start = Double(turn) * every
            return SpeakerSegment(
                speakerId: 1, startTime: start, endTime: start + length,
                embedding: [Float](repeating: 0.42, count: 256), qualityScore: 0.95
            )
        }
    }

    func testLowSpeechSkipKeepsQuietRealSpeechSTTReadNothingIn() async throws {
        // 40 s of quiet, continuous talk on the mic. STT reads none of it;
        // the call has one short word. The mic's sound alone is over 30 s.
        let fixture = try lowSpeechFixture(
            duration: 40,
            speechToText: LowSpeechPartialMissSpeechToTextEngine(system: ["Okay."], mic: []),
            diarizedSegments: lowSpeechTurns(1, length: 2, every: 1)
        )
        try writeLowSpeechSamples(lowSpeechVoice(seconds: 40, level: 0.01), to: try XCTUnwrap(fixture.mic))
        start(fixture)
        try await waitUntil { fixture.manager.activeCount == 0 }

        assertSaved(fixture)
    }

    func testLowSpeechSkipKeepsAMicWhoseSpokenPiecesSTTMostlyMissed() async throws {
        // Default mic mode cuts on silence: ten 3-second stretches of quiet
        // voice, one read as a word, nine as nothing.
        let fixture = try lowSpeechFixture(
            duration: 40,
            speechToText: LowSpeechPartialMissSpeechToTextEngine(system: [], mic: ["Yeah."]),
            diarizedSegments: []
        )
        let pieces = (0..<10).flatMap { _ in lowSpeechVoice(seconds: 3, level: 0.01) + silence(1) }
        try writeLowSpeechSamples(pieces, to: try XCTUnwrap(fixture.mic))
        start(fixture)
        try await waitUntil { fixture.manager.activeCount == 0 }

        assertSaved(fixture)
    }

    func testLowSpeechSkipKeepsACallWhoseSpeechSTTMostlyMissed() async throws {
        // The diarizer hears eight 4-second call turns (32 s); STT reads one
        // word in them. The mic is room tone, so only the call decides.
        let fixture = try lowSpeechFixture(
            duration: 50,
            speechToText: LowSpeechPartialMissSpeechToTextEngine(system: ["Okay."], mic: []),
            diarizedSegments: lowSpeechTurns(8, length: 4, every: 6)
        )
        try writeLowSpeechSamples(lowSpeechRoomTone(seconds: 50), to: try XCTUnwrap(fixture.mic))
        start(fixture)
        try await waitUntil { fixture.manager.activeCount == 0 }

        assertSaved(fixture)
    }

    func testLowSpeechSkipKeepsASplitMicMeetingWhoseSpeechSTTMostlyMissed() async throws {
        let fixture = try lowSpeechFixture(
            system: nil,
            duration: 50,
            speechToText: LowSpeechPartialMissSpeechToTextEngine(system: [], mic: ["Yeah."]),
            diarizedSegments: lowSpeechTurns(8, length: 4, every: 6)
        )
        try writeLowSpeechSamples(lowSpeechRoomTone(seconds: 50), to: try XCTUnwrap(fixture.mic))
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

    func testLowSpeechSkipKeepsACallWhoseLastChanceSweepRecoveredOneLineAmongManyMissed() async throws {
        // Nobody's words came through the first pass, so the last-chance pass
        // re-cuts the call track: fifteen 2-second pieces of speech, STT reads
        // one of them. The pieces it read nothing in still count.
        let fixture = try lowSpeechFixture(
            duration: 45,
            speechToText: LowSpeechPartialMissSpeechToTextEngine(system: ["Sounds good."], mic: []),
            diarizedSegments: []
        )
        try writeLowSpeechSamples(lowSpeechVoice(seconds: 3, level: 0.05) + silence(42), to: try XCTUnwrap(fixture.mic))
        let call = (0..<15).flatMap { _ in lowSpeechVoice(seconds: 2, level: 0.05) + silence(1) }
        try writeLowSpeechSamples(call, to: try XCTUnwrap(fixture.system))
        start(fixture)
        try await waitUntil { fixture.manager.activeCount == 0 }

        assertSaved(fixture)
    }

    // MARK: Quiet speech the detectors only partly heard

    func testLowSpeechSkipKeepsAQuietCallTheDiarizerOnlyPartlyHeard() async throws {
        // A quiet remote voice talks for 40 s; the diarizer catches one 2 s
        // turn and STT reads one word in it. The mic is room tone (a muted
        // caller). The call's waveform still rises and falls like speech.
        let fixture = try lowSpeechFixture(
            duration: 50,
            speechToText: LowSpeechPartialMissSpeechToTextEngine(system: ["Okay."], mic: []),
            diarizedSegments: lowSpeechTurns(1, length: 2, every: 1)
        )
        try writeLowSpeechSamples(lowSpeechRoomTone(seconds: 50), to: try XCTUnwrap(fixture.mic))
        let call = lowSpeechMixed(lowSpeechVoice(seconds: 40, level: 0.005), lowSpeechRoomTone(seconds: 40)) + lowSpeechRoomTone(seconds: 10)
        try writeLowSpeechSamples(call, to: try XCTUnwrap(fixture.system))
        start(fixture)
        try await waitUntil { fixture.manager.activeCount == 0 }

        assertSaved(fixture)
    }

    func testLowSpeechSkipKeepsQuietMicSpeechUnderTheSpeechThreshold() async throws {
        // 40 s of quiet mic talk (under the 0.003 speech threshold) and one
        // louder 1 s phrase the threshold does catch. The call has one word.
        let fixture = try lowSpeechFixture(
            duration: 45,
            speechToText: LowSpeechPartialMissSpeechToTextEngine(system: ["Okay."], mic: []),
            diarizedSegments: lowSpeechTurns(1, length: 2, every: 1)
        )
        let talk = lowSpeechVoice(seconds: 1, level: 0.05) + silence(1) + lowSpeechVoice(seconds: 40, level: 0.005) + silence(3)
        let mic = lowSpeechMixed(talk, lowSpeechRoomTone(seconds: 45))
        try writeLowSpeechSamples(mic, to: try XCTUnwrap(fixture.mic))
        try writeLowSpeechSamples(lowSpeechOneWordCall(seconds: 45), to: try XCTUnwrap(fixture.system))
        start(fixture)
        try await waitUntil { fixture.manager.activeCount == 0 }

        assertSaved(fixture)
    }

    func testLowSpeechSkipKeepsQuietMicSpeechNextToALoudKnock() async throws {
        // 40 s of quiet talk in a 60 s meeting, plus a 1 s desk knock loud
        // enough to raise the mic's speech threshold over all of the talk.
        let fixture = try lowSpeechFixture(
            duration: 60,
            speechToText: LowSpeechPartialMissSpeechToTextEngine(system: ["Okay."], mic: []),
            diarizedSegments: lowSpeechTurns(1, length: 2, every: 1)
        )
        let knock: [Float] = (0..<16_000).map { index -> Float in
            let t = Double(index) / 16_000
            return Float(0.5 * sin(2 * Double.pi * 90 * t))
        }
        let mic = silence(5) + knock + silence(4) + lowSpeechVoice(seconds: 40, level: 0.01) + lowSpeechRoomTone(seconds: 10)
        try writeLowSpeechSamples(mic, to: try XCTUnwrap(fixture.mic))
        try writeLowSpeechSamples(lowSpeechOneWordCall(seconds: 60), to: try XCTUnwrap(fixture.system))
        start(fixture)
        try await waitUntil { fixture.manager.activeCount == 0 }

        assertSaved(fixture)
    }

    func testLowSpeechSkipKeepsQuietTalkFollowedByALongFan() async throws {
        // A soft remote voice talks for 40 s in a quiet room, then their
        // open line carries a fan for 500 s: most of the call track is fan
        // noise, louder than the talk's peaks. The diarizer catches one 2 s
        // turn and STT reads one word; the mic is room tone.
        let fixture = try lowSpeechFixture(
            duration: 540,
            speechToText: LowSpeechPartialMissSpeechToTextEngine(system: ["Okay."], mic: []),
            diarizedSegments: lowSpeechTurns(1, length: 2, every: 1)
        )
        let quietRoom = lowSpeechRoomTone(seconds: 40).map { $0 * 0.26 }
        let call = lowSpeechMixed(lowSpeechVoice(seconds: 40, level: 0.003), quietRoom) + lowSpeechFan(seconds: 500)
        try writeLowSpeechSamples(lowSpeechRoomTone(seconds: 540), to: try XCTUnwrap(fixture.mic))
        try writeLowSpeechSamples(call, to: try XCTUnwrap(fixture.system))
        start(fixture)
        try await waitUntil { fixture.manager.activeCount == 0 }

        assertSaved(fixture)
    }

    func testLowSpeechSkipKeepsContinuousCompressedCallSpeech() async throws {
        // 40 s of compressed remote speech: its loudness only swings between
        // 0.6 and 1, with no pauses. The diarizer catches one 2 s turn and
        // STT reads one word; the mic is room tone.
        let fixture = try lowSpeechFixture(
            duration: 45,
            speechToText: LowSpeechPartialMissSpeechToTextEngine(system: ["Okay."], mic: []),
            diarizedSegments: lowSpeechTurns(1, length: 2, every: 1)
        )
        let compressed: [Float] = (0..<Int(40 * 16_000)).map { index in
            let t = Double(index) / 16_000
            return Float(0.02 * (0.8 + 0.2 * sin(2 * .pi * 4 * t)) * sin(2 * .pi * 180 * t))
        }
        let call = lowSpeechMixed(compressed, lowSpeechRoomTone(seconds: 40)) + lowSpeechRoomTone(seconds: 5)
        try writeLowSpeechSamples(lowSpeechRoomTone(seconds: 45), to: try XCTUnwrap(fixture.mic))
        try writeLowSpeechSamples(call, to: try XCTUnwrap(fixture.system))
        start(fixture)
        try await waitUntil { fixture.manager.activeCount == 0 }

        assertSaved(fixture)
    }

    func testLowSpeechSkipStillDropsAMeetingWithOnlyTenSecondsOfTalk() async throws {
        // 10 s of clear talk on the mic, then 50 s of room tone; the call is
        // silent. The waveform scan hears the 10 s and nothing else.
        let fixture = try lowSpeechFixture(
            duration: 60,
            speechToText: LowSpeechPartialMissSpeechToTextEngine(system: [], mic: ["Hello there."]),
            diarizedSegments: []
        )
        let mic = lowSpeechVoice(seconds: 10, level: 0.05) + lowSpeechRoomTone(seconds: 50)
        try writeLowSpeechSamples(mic, to: try XCTUnwrap(fixture.mic))
        try writeLowSpeechSamples(silence(60), to: try XCTUnwrap(fixture.system))
        start(fixture)
        try await waitUntil { fixture.manager.activeCount == 0 && fixture.manager.displayStatus == .skippedLowSpeech }

        assertSkipped(fixture)
    }

    func testLowSpeechSkipStillDropsASilentMeetingWithRoomTone() async throws {
        // A full minute of nothing: room tone on the mic, digital silence on
        // the call, no words. Capture was clean, so it's skipped.
        let fixture = try lowSpeechFixture(
            duration: 60,
            speechToText: MetadataStubSpeechToTextEngine(transcript: ""),
            diarizedSegments: []
        )
        try writeLowSpeechSamples(lowSpeechRoomTone(seconds: 60), to: try XCTUnwrap(fixture.mic))
        try writeLowSpeechSamples(silence(60), to: try XCTUnwrap(fixture.system))
        start(fixture)
        try await waitUntil { fixture.manager.activeCount == 0 && fixture.manager.displayStatus == .skippedLowSpeech }

        assertSkipped(fixture)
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
