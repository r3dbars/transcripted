import XCTest
import Combine
import FluidAudio
import AVFoundation
@testable import TranscriptedCore

/// On laptop speakers the mic hears the other people too. Their words must
/// show up once (from system audio), not again as "You" or as extra local
/// speakers, while everything the local user actually says is kept.
@available(macOS 14.0, *)
final class MicSpeakerEchoTests: XCTestCase {

    private typealias Line = MicSpeakerEchoFilter.Line
    private typealias Span = MicCallTurnSplitter.Span

    private let remoteTurn = Line(
        start: 10, end: 16,
        text: "If we're going for fashion in our cases, we should look at a curved or double curved case."
    )

    private func outcome(_ mic: Line, _ system: [Line]) -> MicSpeakerEchoFilter.Outcome {
        MicSpeakerEchoFilter.outcomes(mic: [mic], system: system)[0]
    }

    private func keptText(_ mic: Line, _ system: [Line]) -> String? {
        switch outcome(mic, system) {
        case .unchanged: return mic.text
        case .trimmed(let text, _, _, _): return text
        case .dropped: return nil
        }
    }

    // MARK: - Echo Filtering vs Local Speech

    func testMicEchoIsDroppedWhileLocalReplyAndTimingSurvive() {
        let pureEcho = Line(
            start: 10.1, end: 15.9,
            text: "if we're going for fashion in our cases we should look at a curved or double curved case"
        )
        XCTAssertEqual(outcome(pureEcho, [remoteTurn]), .dropped)

        let echoThenLocal = Line(
            start: 10, end: 16,
            text: "If we're going for fashion in our cases, we should look at a curved or double curved case. Honestly the battery matters more to me."
        )
        XCTAssertEqual(keptText(echoThenLocal, [remoteTurn]), "Honestly the battery matters more to me.")
        guard case .trimmed(_, let start, let end, let removed) = outcome(echoThenLocal, [remoteTurn]) else {
            return XCTFail("expected a trim")
        }
        XCTAssertEqual(removed.count, 1)
        XCTAssertGreaterThan(start, 13, "kept reply is timed where it was said, not at echo start")
        XCTAssertEqual(end, 16, accuracy: 0.01)

        let first = Line(start: 0, end: 4, text: "We could paint the whole case bright orange this time.")
        let second = Line(start: 5.5, end: 9.5, text: "Or maybe go with the matte black finish from last year.")
        let sandwiched = Line(
            start: 0, end: 9.5,
            text: "We could paint the whole case bright orange this time. No, not that one. Or maybe go with the matte black finish from last year."
        )
        XCTAssertEqual(keptText(sandwiched, [first, second]), "No, not that one.")
    }

    func testTimeAlignmentAndPostTurnRepliesAreNotTreatedAsEcho() {
        let remote = Line(start: 20, end: 23, text: "Can we meet on Tuesday at three?")
        XCTAssertEqual(outcome(Line(start: 23.4, end: 26, text: "Tuesday at three works for me."), [remote]), .unchanged)
        XCTAssertEqual(outcome(Line(start: 40, end: 46, text: remoteTurn.text), [remoteTurn]), .unchanged)

        let earlier = Line(start: 0, end: 4, text: "We should lock the launch date before the board meeting.")
        let other = Line(start: 9.8, end: 14.5, text: "Sure, and the press kit needs new photos.")
        let laterMic = Line(start: 10, end: 14, text: "We should lock the launch date before the board meeting.")
        XCTAssertEqual(MicSpeakerEchoFilter.outcomes(mic: [laterMic], system: [earlier, other]), [.unchanged])

        let ordered = Line(start: 0, end: 4, text: "Not Monday, let's ship Friday.")
        XCTAssertEqual(outcome(Line(start: 0.5, end: 3.5, text: "Ship Friday, not Monday."), [ordered]), .unchanged)
    }

    func testNegationsCorrectedNumbersAndQuotesKeepLocalMeaningWhole() {
        let canShip = Line(start: 0, end: 3, text: "We can ship the release on Friday.")
        XCTAssertEqual(outcome(Line(start: 0, end: 3, text: "We cannot ship the release on Friday."), [canShip]), .unchanged)

        let doIt = Line(start: 0, end: 3, text: "we absolutely should do this today")
        XCTAssertEqual(outcome(Line(start: 0, end: 3, text: "we absolutely should not do this today"), [doIt]), .unchanged)

        let sendToday = Line(start: 0, end: 3, text: "Please ship this build today.")
        XCTAssertEqual(keptText(Line(start: 0, end: 3, text: "Never ship this build today."), [sendToday]), "Never ship this build today.")

        let units = Line(start: 0, end: 3, text: "We should send fifteen units to the warehouse.")
        XCTAssertEqual(outcome(Line(start: 0, end: 3, text: "We should send fifty units to the warehouse."), [units]), .unchanged)

        let longTurn = Line(
            start: 0, end: 40,
            text: "First the login screen, then the billing page, then the settings and the export flow, and after that we look at analytics and the admin tools before the release."
        )
        XCTAssertEqual(outcome(Line(start: 12, end: 15, text: "Wait, the billing page is blocked on legal."), [longTurn]), .unchanged)

        let jp = Line(start: 0, end: 3, text: "今日はこの製品を出荷します")
        XCTAssertEqual(outcome(Line(start: 0.1, end: 2.9, text: "今日はこの製品を出荷します"), [jp]), .dropped)
        XCTAssertEqual(keptText(Line(start: 0, end: 3, text: "今日はこの製品を出荷しません"), [jp]), "今日はこの製品を出荷しません")
    }

    func testSpeakerBoundaryAndAcousticGatesControlEchoRemoval() {
        let first = Line(start: 0, end: 1, text: "Thursday at", speaker: 2)
        let sameSpeaker = Line(start: 1.1, end: 1.8, text: "noon.", speaker: 2)
        let otherSpeaker = Line(start: 1.1, end: 1.8, text: "noon.", speaker: 3)
        let mic = Line(start: 0.1, end: 1.8, text: "Thursday at noon.")
        XCTAssertEqual(outcome(mic, [first, sameSpeaker]), .dropped)
        XCTAssertEqual(outcome(mic, [first, otherSpeaker]), .unchanged)

        let overlapping = Line(start: 10.1, end: 15.9, text: remoteTurn.text)
        XCTAssertEqual(
            MicSpeakerEchoFilter.outcomes(mic: [overlapping], system: [remoteTurn], callReachedMic: { _ in false }),
            [.unchanged]
        )
        XCTAssertEqual(
            MicSpeakerEchoFilter.outcomes(mic: [overlapping], system: [remoteTurn], micLeadsCall: { _ in true }),
            [.unchanged]
        )
    }

    // MARK: - Turn Splitting & Loudness Direction

    func testCallTurnSplitterCutsOnlyWhereMicHeardTheCall() {
        let callTurns = [Span(start: 0, end: 12), Span(start: 20, end: 30)]
        XCTAssertEqual(
            MicCallTurnSplitter.split([Span(start: 0, end: 30)], callTurns: callTurns, micHeardCall: { _ in true }, quietestTime: { near, _ in near }),
            [Span(start: 0, end: 12), Span(start: 12, end: 20), Span(start: 20, end: 30)]
        )
        XCTAssertEqual(
            MicCallTurnSplitter.split([Span(start: 0, end: 30)], callTurns: callTurns, micHeardCall: { _ in false }, quietestTime: { near, _ in near }),
            [Span(start: 0, end: 30)]
        )

        let call = Self.syllableLoudness(frames: 120, seed: 21)
        let other = Self.syllableLoudness(frames: 120, seed: 22)
        let micFrames = (0..<120).map { $0 < 60 ? 0.3 * call[$0] : other[$0] }
        let stretch = [Span(start: 0, end: 12)]
        XCTAssertTrue(MicCallTurnSplitter.micFollowedCall(around: 2...3, callStretches: stretch, micFrames: micFrames, callFrames: call, frameDuration: 0.1))
        XCTAssertFalse(MicCallTurnSplitter.micFollowedCall(around: 9...10, callStretches: stretch, micFrames: micFrames, callFrames: call, frameDuration: 0.1))

        let lateCall = Array(repeating: Float(0.01), count: 4) + call.dropLast(4)
        XCTAssertTrue(MicCallTurnSplitter.micLeadsCall(during: 0...8, micFrames: call, callFrames: Array(lateCall), frameDuration: 0.1))
        XCTAssertFalse(MicCallTurnSplitter.micLeadsCall(during: 0...8, micFrames: call.map { 0.3 * $0 }, callFrames: call, frameDuration: 0.1))
    }

    // MARK: - Voiceprint Isolation & End-to-End Pipeline

    func testSplitMicPlanDropsEchoEmbeddingsAndRemoteMatch() {
        let echo = SpeakerSegment(speakerId: 1, startTime: 0, endTime: 4, embedding: [1, 0], qualityScore: 0.9)
        let local = SpeakerSegment(speakerId: 1, startTime: 5, endTime: 9, embedding: [0, 1], qualityScore: 0.9)
        let plan = Transcription.MicChannelPlan(
            speakerSegments: [echo, local],
            transcribedSegments: [(segment: echo, text: "remote words"), (segment: local, text: "local words")],
            embeddingsPerSpeaker: [1: [[1, 0], [0, 1]]],
            nonGhostMeans: [1: [0.7, 0.7]],
            matchResults: [1: (UUID(), 0.9, 0.1, 0.9, 0.1)],
            idRemap: [:],
            newProfileSpecs: [],
            speakerThresholds: .weSpeaker
        )
        let kept = plan.keepingTranscribedSegments([(segment: local, text: "local words")])
        XCTAssertNil(kept.matchResults[1], "local reply must not inherit a remote identity matched with echo")
        XCTAssertNil(kept.nonGhostMeans[1], "mixed speaker must not blend into a saved profile")
        XCTAssertEqual(kept.newProfileSpecs.map(\.meanEmbedding), [[0, 1]])
        XCTAssertEqual(kept.embeddingsPerSpeaker[1], [[0, 1]])
    }

    @MainActor
    func testMultichannelPipelineSuppressesEchoWithoutDoublingRemoteOrEatingHeadphoneSpeech() async throws {
        let speakerTracks = try makeTracks(echo: true)
        let merged = try await run(
            speakerTracks,
            engine: ScriptedEngine(system: [Self.remoteFirst, Self.remoteSecond], mic: [Self.remoteFirst, Self.localReply]),
            splitLocalSpeakers: false
        )
        XCTAssertEqual(merged.systemUtterances.map(\.transcript), [Self.remoteFirst, Self.remoteSecond])
        XCTAssertEqual(merged.micUtterances.map(\.transcript), [Self.localReply])

        let split = try await run(
            speakerTracks,
            engine: ScriptedEngine(system: [Self.remoteFirst, Self.remoteSecond], mic: [Self.remoteFirst, Self.localReply]),
            splitLocalSpeakers: true
        )
        XCTAssertEqual(split.micUtterances.map(\.transcript), [Self.localReply])
        let localSpeaker = try XCTUnwrap(split.micUtterances.first?.persistentSpeakerId)
        XCTAssertEqual(split.newlyCreatedMicProfileIds, [localSpeaker])

        // Headphones: even identical overlapping words stay because mic loudness does not follow the call.
        let headphoneTracks = try makeTracks(echo: false)
        let headphoneResult = try await run(
            headphoneTracks,
            engine: ScriptedEngine(system: [Self.remoteFirst, Self.remoteSecond], mic: [Self.remoteFirst, Self.localReply]),
            splitLocalSpeakers: false
        )
        XCTAssertEqual(headphoneResult.micUtterances.map(\.transcript), [Self.remoteFirst, Self.localReply])
    }

    // MARK: - Fixtures

    private static let remoteFirst = "The titanium case was marketed quite heavily in the space program."
    private static let remoteSecond = "I have not received any specific visuals for the double curved design yet."
    private static let localReply = "Sounds good, I'll send the battery numbers after lunch."

    private struct Tracks { let root, mic, system: URL }

    private static func syllableLoudness(frames: Int, seed: UInt64) -> [Float] {
        var state = seed
        return (0..<frames).map { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return 0.01 + 0.2 * Float(state >> 40) / Float(1 << 24)
        }
    }

    private func makeTracks(echo: Bool) throws -> Tracks {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MicSpeakerEchoTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let rate = 48_000
        func env(_ t: Double, _ hz: Double) -> Double { 0.55 + 0.45 * sin(2 * Double.pi * hz * t) }
        var system = [Float](repeating: 0, count: rate * 10)
        var mic = [Float](repeating: 0, count: rate * 10)
        for (start, end, hz) in [(0.5, 4.0, 1.7), (5.0, 9.5, 2.3)] {
            for i in Int(start * Double(rate))..<Int(end * Double(rate)) {
                let t = Double(i) / Double(rate)
                system[i] = Float(0.1 * env(t, hz) * sin(2 * Double.pi * 220 * t))
            }
        }
        if echo {
            for i in Int(0.5 * Double(rate))..<Int(4.0 * Double(rate)) { mic[i] = 0.33 * system[i] }
        }
        let local: (Double, Double) = echo ? (6.0, 8.5) : (1.0, 3.0)
        for i in Int(local.0 * Double(rate))..<Int(local.1 * Double(rate)) {
            let t = Double(i) / Double(rate)
            mic[i] = Float(0.1 * env(t, 3.1) * sin(2 * Double.pi * 310 * t))
        }
        if !echo {
            for i in Int(6.0 * Double(rate))..<Int(8.5 * Double(rate)) {
                let t = Double(i) / Double(rate)
                mic[i] = Float(0.1 * env(t, 2.9) * sin(2 * Double.pi * 440 * t))
            }
        }
        let tracks = Tracks(root: root, mic: root.appendingPathComponent("mic.wav"), system: root.appendingPathComponent("system.wav"))
        try writeWAV(to: tracks.mic, samples: mic)
        try writeWAV(to: tracks.system, samples: system)
        return tracks
    }

    @MainActor
    private func run(_ tracks: Tracks, engine: ScriptedEngine, splitLocalSpeakers: Bool) async throws -> TranscriptionResult {
        let dbRoot = tracks.root.appendingPathComponent("db-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dbRoot, withIntermediateDirectories: true)
        let transcription = Transcription(
            speechToText: engine,
            diarization: TwoTurnDiarizer(turns: [(0.5, 4.0), (5.0, 9.5)]),
            speakerStore: SpeakerDatabase(path: dbRoot.appendingPathComponent("speakers.sqlite").path),
            speakerClipsDirectory: dbRoot.appendingPathComponent("clips")
        )
        return try await transcription.transcribeMultichannel(
            micURL: tracks.mic, systemURL: tracks.system, splitLocalSpeakers: splitLocalSpeakers
        )
    }

    private func writeWAV(to url: URL, samples: [Float]) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        samples.withUnsafeBufferPointer { if let base = $0.baseAddress { channel.update(from: base, count: samples.count) } }
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    }
}

@available(macOS 14.0, *)
@MainActor
private final class ScriptedEngine: SpeechToTextEngine {
    nonisolated let objectWillChange = ObservableObjectPublisher()
    var isReady = true
    let usesRepresentativeLanguageSamples = false
    private var system: [String], mic: [String]
    init(system: [String], mic: [String]) { self.system = system; self.mic = mic }
    func initialize() async { isReady = true }
    func cleanup() { isReady = false }
    func transcribeSegment(samples: [Float], source: AudioSource) async throws -> String {
        if source == .microphone { return mic.isEmpty ? "" : mic.removeFirst() }
        return system.isEmpty ? "" : system.removeFirst()
    }
}

@available(macOS 14.0, *)
@MainActor
private final class TwoTurnDiarizer: DiarizationEngine {
    nonisolated let objectWillChange = ObservableObjectPublisher()
    var isReady = true
    private let turns: [(Double, Double)]
    init(turns: [(Double, Double)]) { self.turns = turns }
    func initialize() async { isReady = true }
    func cleanup() { isReady = false }
    func diarizeOffline(samples: [Float], sampleRate: Int) async throws -> [SpeakerSegment] {
        [
            SpeakerSegment(speakerId: 0, startTime: turns[0].0, endTime: turns[0].1, embedding: [1, 0], qualityScore: 0.95),
            SpeakerSegment(speakerId: 1, startTime: turns[1].0, endTime: turns[1].1, embedding: [0, 1], qualityScore: 0.95)
        ]
    }
    func diarizeOffline(audioURL: URL) async throws -> [SpeakerSegment] { try await diarizeOffline(samples: [], sampleRate: 16_000) }
}
