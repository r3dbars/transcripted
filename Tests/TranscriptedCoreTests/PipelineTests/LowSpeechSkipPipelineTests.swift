import XCTest
import FluidAudio
import Combine
@testable import TranscriptedCore

/// Promise: a live meeting started with a speech minimum is dropped when its
/// capture was clean and it has almost no speech. A dropped meeting leaves no
/// Markdown, retained audio, failed row, scratch audio or voice profile. A
/// meeting with enough speech, or with a broken mic track, is always saved.
@available(macOS 14.0, *)
@MainActor
extension TranscriptionTaskManagerMetadataTests {
    private struct LowSpeechFixture {
        let manager: TranscriptionTaskManager
        let mic: URL
        let system: URL
        let transcripts: URL
        let retained: URL
    }

    private func lowSpeechFixture(speechToText: (any SpeechToTextEngine)? = nil) throws -> LowSpeechFixture {
        let retained = tempDirectory
            .appendingPathComponent("transcripts", isDirectory: true)
            .appendingPathComponent("audio", isDirectory: true)
        let manager = makeManager(
            speechToText: speechToText ?? MetadataStubSpeechToTextEngine(
                transcript: "A few quick words.",
                micTranscript: "Hello from the room."
            ),
            diarization: MetadataStubDiarizationEngine(segments: singleSpeakerSegments(duration: 3)),
            retainedAudioDirectory: retained
        )
        let scratch = tempDirectory.appendingPathComponent("audio")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let mic = scratch.appendingPathComponent("live-mic.wav")
        let system = scratch.appendingPathComponent("live-system.wav")
        try writeMonoWAV(to: mic, duration: 3)
        try writeMonoWAV(to: system, duration: 3)
        return LowSpeechFixture(
            manager: manager,
            mic: mic,
            system: system,
            transcripts: tempDirectory.appendingPathComponent("transcripts"),
            retained: retained
        )
    }

    private func savedMarkdown(in folder: URL) -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return items.filter { $0.pathExtension == "md" }
    }

    private func start(_ fixture: LowSpeechFixture, minimum: TimeInterval? = 30) {
        fixture.manager.startTranscription(
            micURL: fixture.mic,
            systemURL: fixture.system,
            outputFolder: fixture.transcripts,
            healthInfo: nil,
            sessionLength: 60,
            minimumSpeechSeconds: minimum
        )
    }

    private func assertSkipped(_ fixture: LowSpeechFixture, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(fixture.manager.displayStatus, .skippedLowSpeech, file: file, line: line)
        XCTAssertTrue(savedMarkdown(in: fixture.transcripts).isEmpty, "no Markdown for a skipped meeting", file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.retained.path), "no retained audio", file: file, line: line)
        for url in [fixture.mic, fixture.system] {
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

    func testLowSpeechSkipDropsACleanShortCall() async throws {
        let fixture = try lowSpeechFixture()
        start(fixture)
        try await waitUntil { fixture.manager.activeCount == 0 && fixture.manager.displayStatus == .skippedLowSpeech }

        assertSkipped(fixture)
        XCTAssertEqual(fixture.manager.lastLowSpeechSkipMinimumSeconds, 30, "the pill shows the minimum Core used")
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
