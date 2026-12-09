import XCTest
import Combine
import AVFoundation
import FluidAudio
@testable import TranscriptedCore

/// Promise: a live meeting started with a speech minimum is dropped after
/// transcription when it holds less speech than that, leaving no Markdown, no
/// retained audio, no failed row and no scratch audio; one started without a
/// minimum, or with enough speech, is saved exactly as before.
@available(macOS 14.0, *)
@MainActor
extension TranscriptionTaskManagerMetadataTests {
    private func lowSpeechFixture(
        tracks: Set<AudioSource>
    ) throws -> (manager: TranscriptionTaskManager, mic: URL?, system: URL?, transcripts: URL, retained: URL) {
        let retained = tempDirectory
            .appendingPathComponent("transcripts", isDirectory: true)
            .appendingPathComponent("audio", isDirectory: true)
        let manager = makeManager(
            speechToText: MetadataStubSpeechToTextEngine(transcript: "A few quick words."),
            diarization: MetadataStubDiarizationEngine(segments: singleSpeakerSegments(duration: 3)),
            retainedAudioDirectory: retained
        )
        let scratch = tempDirectory.appendingPathComponent("audio")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        var mic: URL?
        var system: URL?
        if tracks.contains(.microphone) {
            let url = scratch.appendingPathComponent("live-mic.wav")
            try writeMonoWAV(to: url, duration: 3)
            mic = url
        }
        if tracks.contains(.system) {
            let url = scratch.appendingPathComponent("live-system.wav")
            try writeMonoWAV(to: url, duration: 3)
            system = url
        }
        return (manager, mic, system, tempDirectory.appendingPathComponent("transcripts"), retained)
    }

    private func savedMarkdown(in folder: URL) -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return items.filter { $0.pathExtension == "md" }
    }

    func testCallAudioMeetingUnderTheMinimumIsNotSaved() async throws {
        let fixture = try lowSpeechFixture(tracks: [.system])
        fixture.manager.startTranscription(
            micURL: fixture.mic,
            systemURL: fixture.system,
            outputFolder: fixture.transcripts,
            sessionLength: 60,
            minimumSpeechSeconds: 30
        )
        try await waitUntil { fixture.manager.activeCount == 0 && fixture.manager.displayStatus == .skippedLowSpeech }

        XCTAssertTrue(savedMarkdown(in: fixture.transcripts).isEmpty, "no Markdown for a skipped meeting")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.retained.path), "no retained audio for a skipped meeting")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.system!.path), "scratch audio is cleaned up")
        XCTAssertTrue(fixture.manager.failedTranscriptionManager.failedTranscriptions.isEmpty, "a skip is not a failure")
        XCTAssertNil(fixture.manager.lastFailureDiagnosticMessage)
        XCTAssertNil(fixture.manager.speakerNamingRequest, "nobody is asked to name voices from a skipped meeting")
    }

    func testMicOnlyMeetingUnderTheMinimumIsNotSaved() async throws {
        let fixture = try lowSpeechFixture(tracks: [.microphone])
        fixture.manager.startTranscription(
            micURL: fixture.mic,
            systemURL: nil,
            outputFolder: fixture.transcripts,
            sessionLength: 60,
            minimumSpeechSeconds: 30
        )
        try await waitUntil { fixture.manager.activeCount == 0 && fixture.manager.displayStatus == .skippedLowSpeech }

        XCTAssertTrue(savedMarkdown(in: fixture.transcripts).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.retained.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.mic!.path))
        XCTAssertTrue(fixture.manager.failedTranscriptionManager.failedTranscriptions.isEmpty)
    }

    func testSwitchOffKeepsTheSameShortMeeting() async throws {
        let fixture = try lowSpeechFixture(tracks: [.system])
        fixture.manager.startTranscription(
            micURL: fixture.mic,
            systemURL: fixture.system,
            outputFolder: fixture.transcripts,
            sessionLength: 60
        )
        try await waitUntil { fixture.manager.activeCount == 0 }

        XCTAssertNotEqual(fixture.manager.displayStatus, .skippedLowSpeech)
        XCTAssertEqual(savedMarkdown(in: fixture.transcripts).count, 1, "without a minimum the meeting is saved")
    }

    func testMeetingWithEnoughSpeechIsKeptWhenTheSwitchIsOn() async throws {
        let fixture = try lowSpeechFixture(tracks: [.system])
        fixture.manager.startTranscription(
            micURL: fixture.mic,
            systemURL: fixture.system,
            outputFolder: fixture.transcripts,
            sessionLength: 60,
            minimumSpeechSeconds: 2
        )
        try await waitUntil { fixture.manager.activeCount == 0 }

        XCTAssertNotEqual(fixture.manager.displayStatus, .skippedLowSpeech)
        XCTAssertEqual(savedMarkdown(in: fixture.transcripts).count, 1, "3 s of talk clears a 2 s minimum")
    }
}
