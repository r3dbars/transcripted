import XCTest
@testable import TranscriptedCore

/// Promise: when the host gives its live meetings folder, a meeting whose
/// library changed while it transcribed is saved in the new library, with its
/// retained audio next to the saved Markdown, never split across libraries.
@available(macOS 14.0, *)
@MainActor
extension TranscriptionTaskManagerMetadataTests {
    func testLibrarySwitchDuringTranscriptionKeepsMarkdownAndAudioTogether() async throws {
        let oldMeetings = tempDirectory.appendingPathComponent("OldLibrary/meetings", isDirectory: true)
        let newMeetings = tempDirectory.appendingPathComponent("NewLibrary/meetings", isDirectory: true)
        try FileManager.default.createDirectory(at: oldMeetings, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newMeetings, withIntermediateDirectories: true)
        let manager = makeLibraryFollowingManager(
            liveMeetings: newMeetings,
            // A stale audio root, as if the switch landed between two reads.
            retainedAudioDirectory: oldMeetings.appendingPathComponent("audio", isDirectory: true)
        )
        let audioURL = tempDirectory.appendingPathComponent("library-switch-\(UUID().uuidString).wav")
        try writeMonoWAV(to: audioURL, duration: 2.5)

        // The job started while the old library was selected.
        manager.startImportedTranscription(audioURL: audioURL, outputFolder: oldMeetings, meetingTitle: "Synthetic call")
        try await waitUntil { manager.lastSavedTranscriptURL != nil && manager.activeTasks.isEmpty }

        let saved = try XCTUnwrap(manager.lastSavedTranscriptURL)
        XCTAssertEqual(saved.deletingLastPathComponent().standardizedFileURL, newMeetings.standardizedFileURL)
        let retained = try FileManager.default.contentsOfDirectory(
            atPath: newMeetings.appendingPathComponent("audio", isDirectory: true).path
        )
        XCTAssertEqual(retained.count, 1, "the audio folder sits next to the saved Markdown")
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldMeetings.appendingPathComponent("audio").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: oldMeetings.path), [])
    }

    func testReplacementRunKeepsItsTargetFolder() {
        let liveMeetings = tempDirectory.appendingPathComponent("NewLibrary/meetings", isDirectory: true)
        let manager = makeLibraryFollowingManager(liveMeetings: liveMeetings, retainedAudioDirectory: nil)
        let startFolder = tempDirectory.appendingPathComponent("OldLibrary/meetings", isDirectory: true)
        let target = startFolder.appendingPathComponent("Call_2026-12-09.md")

        XCTAssertEqual(manager.resolvedTranscriptOutputFolder(startFolder, replacing: target), startFolder)
        XCTAssertEqual(manager.resolvedTranscriptOutputFolder(startFolder, replacing: nil), liveMeetings)
        XCTAssertNil(manager.resolvedRetainedAudioDirectory(forSavedTranscript: target),
                     "retention off stays off")
    }

    private func makeLibraryFollowingManager(liveMeetings: URL, retainedAudioDirectory: URL?) -> TranscriptionTaskManager {
        let paths = CoreStoragePaths(
            transcripts: tempDirectory.appendingPathComponent("transcripts"),
            speakerDB: tempDirectory.appendingPathComponent("speakers.sqlite"),
            statsDB: tempDirectory.appendingPathComponent("stats.sqlite"),
            failedQueue: tempDirectory.appendingPathComponent("failed_transcriptions.json"),
            speakerClips: tempDirectory.appendingPathComponent("speaker_clips"),
            audioCaptures: tempDirectory.appendingPathComponent("audio"),
            logs: tempDirectory.appendingPathComponent("logs")
        )
        for folder in [paths.audioCaptures, paths.speakerClips, paths.logs] {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        return TranscriptionTaskManager(
            failedTranscriptionManager: FailedTranscriptionManager(paths: paths),
            speechToText: MetadataStubSpeechToTextEngine(transcript: "Synthetic library switch check."),
            diarization: MetadataStubDiarizationEngine(segments: [SpeakerSegment(
                speakerId: 1, startTime: 0, endTime: 2,
                embedding: [Float](repeating: 0.42, count: 256), qualityScore: 0.95
            )]),
            speakerStore: SpeakerDatabase(path: paths.speakerDB.path),
            speakerClipsDirectory: paths.speakerClips,
            cleanupDirectories: [paths.audioCaptures, paths.speakerClips],
            retainedAudioDirectory: retainedAudioDirectory,
            transcriptOutputFolderProvider: { liveMeetings },
            statsStore: MetadataCapturingStatsStore()
        )
    }
}
