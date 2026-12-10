import XCTest
@testable import TranscriptedCore

@available(macOS 14.0, *)
@MainActor
extension TranscriptionTaskManagerMetadataTests {
    func testStartImportedTranscriptionDoesNotDeleteOutOfSandboxFileAfterSuccess() async throws {
        let manager = makeManager(
            speechToText: MetadataStubSpeechToTextEngine(transcript: "Imported meeting artifact."),
            diarization: MetadataStubDiarizationEngine(segments: [
                SpeakerSegment(
                    speakerId: 1,
                    startTime: 0,
                    endTime: 2,
                    embedding: [Float](repeating: 0.42, count: 256),
                    qualityScore: 0.95
                )
            ])
        )
        let externalURL = tempDirectory.appendingPathComponent("outside-success.wav")
        try writeMonoWAV(to: externalURL, duration: 2.5)

        manager.startImportedTranscription(
            audioURL: externalURL,
            outputFolder: tempDirectory.appendingPathComponent("transcripts"),
            meetingTitle: "Imported customer call"
        )

        try await waitUntil {
            manager.lastSavedTranscriptURL != nil && manager.activeTasks.isEmpty
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: externalURL.path))
    }

    func testImportedMidPipelineFailureArchivesToFailedQueueBeforeDeletingScratch() async throws {
        let retainedAudioDirectory = tempDirectory
            .appendingPathComponent("transcripts", isDirectory: true)
            .appendingPathComponent("audio", isDirectory: true)
        let manager = makeManager(
            speechToText: MetadataStubSpeechToTextEngine(transcript: "ignored"),
            retainedAudioDirectory: retainedAudioDirectory
        )
        let scratchDirectory = tempDirectory.appendingPathComponent("audio")
        try FileManager.default.createDirectory(at: scratchDirectory, withIntermediateDirectories: true)
        let scratchURL = scratchDirectory.appendingPathComponent("imported-mid-pipeline.wav")
        try writeMonoWAV(to: scratchURL, duration: 2.5)
        let taskId = UUID()

        manager.startImportedTranscription(
            taskId: taskId,
            audioURL: scratchURL,
            outputFolder: tempDirectory.appendingPathComponent("transcripts"),
            meetingTitle: "Imported mid-pipeline failure"
        )

        try await waitUntil {
            manager.activeTasks.isEmpty
                && manager.failedTranscriptionManager.failedTranscriptions.count == 1
        }

        let failed = try XCTUnwrap(manager.failedTranscriptionManager.failedTranscriptions.first)
        XCTAssertEqual(failed.id, taskId)
        XCTAssertEqual(failed.meetingTitle, "Imported mid-pipeline failure")
        XCTAssertTrue(failed.systemAudioURL?.path.hasPrefix(retainedAudioDirectory.path + "/") ?? false)
        XCTAssertTrue(failed.audioFilesExist())
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: scratchURL.path),
            "imported scratch must be deleted only after the failed-queue archive is durable"
        )
        XCTAssertNil(manager.lastSavedTranscriptURL)
    }
}
