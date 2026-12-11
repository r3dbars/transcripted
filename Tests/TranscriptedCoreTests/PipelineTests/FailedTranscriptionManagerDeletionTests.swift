import Foundation
import XCTest
@testable import TranscriptedCore

@available(macOS 14.0, *)
extension FailedTranscriptionManagerTests {
    func testDeleteFailedTranscriptionRemovesTinyRetainedAudioAndQueueEntry() throws {
        let paths = makePaths(root: testRoot)
        let archiveRoot = paths.transcripts.appendingPathComponent("audio", isDirectory: true)
        let archivedDirectory = archiveRoot.appendingPathComponent("Tiny_Recoverable_Call_audio", isDirectory: true)
        try FileManager.default.createDirectory(at: archivedDirectory, withIntermediateDirectories: true)

        let archivedMicURL = archivedDirectory.appendingPathComponent("microphone.wav")
        let archivedSystemURL = archivedDirectory.appendingPathComponent("system_audio.wav")
        FileManager.default.createFile(atPath: archivedMicURL.path, contents: Data([0x01]))
        FileManager.default.createFile(atPath: archivedSystemURL.path, contents: Data([0x02]))

        let manager = FailedTranscriptionManager(paths: paths)
        let failedId = UUID()
        XCTAssertTrue(manager.addFailedTranscription(
            id: failedId,
            micAudioURL: archivedMicURL,
            systemAudioURL: archivedSystemURL,
            errorMessage: "Meeting saved before quit. Audio is safe; finish the transcript from Home after reopening."
        ))

        XCTAssertTrue(manager.deleteFailedTranscription(id: failedId))
        XCTAssertTrue(manager.failedTranscriptions.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: archivedMicURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: archivedSystemURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: archivedDirectory.path))

        let persisted = try JSONDecoder.iso8601.decode(
            [FailedTranscription].self,
            from: Data(contentsOf: paths.failedQueue)
        )
        XCTAssertTrue(persisted.isEmpty)
    }

    func testPendingDeletionIgnoresInjectedAudioPaths() throws {
        let paths = makePaths(root: testRoot)
        try FileManager.default.createDirectory(at: paths.audioCaptures, withIntermediateDirectories: true)
        let rowMicURL = paths.audioCaptures.appendingPathComponent("row-mic.wav")
        let unrelatedURL = paths.audioCaptures.appendingPathComponent("unrelated-private.wav")
        FileManager.default.createFile(atPath: rowMicURL.path, contents: Data("row".utf8))
        FileManager.default.createFile(atPath: unrelatedURL.path, contents: Data("unrelated".utf8))

        let manager = FailedTranscriptionManager(paths: paths)
        let failedID = UUID()
        XCTAssertTrue(manager.addFailedTranscription(
            id: failedID,
            micAudioURL: rowMicURL,
            systemAudioURL: nil,
            errorMessage: "Temporary transcription failure"
        ))
        let pendingDeletionURL = paths.failedQueue.deletingLastPathComponent()
            .appendingPathComponent(FailedTranscriptionManager.pendingDeletionFilename)
        let injectedMarker = try JSONSerialization.data(withJSONObject: [[
            "id": failedID.uuidString,
            "micAudioURL": unrelatedURL.absoluteString,
        ]])
        try injectedMarker.write(to: pendingDeletionURL, options: .atomic)

        let relaunched = FailedTranscriptionManager(paths: paths)
        XCTAssertTrue(relaunched.failedTranscriptions.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rowMicURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pendingDeletionURL.path))
    }
}
