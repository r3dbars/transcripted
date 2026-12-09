import XCTest
@testable import TranscriptedCore

/// Promise: a failed meeting stays retryable after the capture library moves
/// in the same session. Move copies its `<stem>_audio` folder into the new
/// library and removes the original, so Retry must find the copy instead of
/// treating the audio as lost and deleting the row.
@available(macOS 14.0, *)
@MainActor
final class FailedTranscriptionLibraryMoveRetryTests: XCTestCase {
    private final class LibraryChoice: @unchecked Sendable {
        private let lock = NSLock()
        private var meetings: URL
        init(_ meetings: URL) { self.meetings = meetings }
        var current: URL {
            get { lock.withLock { meetings } }
            set { lock.withLock { meetings = newValue } }
        }
    }

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FailedTranscriptionLibraryMoveRetryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root,
           root.lastPathComponent.hasPrefix("FailedTranscriptionLibraryMoveRetryTests-") {
            try? FileManager.default.removeItem(at: root)
        }
        root = nil
    }

    private func paths(launchMeetings: URL, library: LibraryChoice) -> CoreStoragePaths {
        CoreStoragePaths(
            transcripts: launchMeetings,
            speakerDB: root.appendingPathComponent("state/speakers.sqlite"),
            statsDB: root.appendingPathComponent("state/stats.sqlite"),
            failedQueue: root.appendingPathComponent("state/failed_transcriptions.json"),
            speakerClips: root.appendingPathComponent("tmp/recordings/speaker_clips", isDirectory: true),
            audioCaptures: root.appendingPathComponent("tmp/recordings", isDirectory: true),
            logs: root.appendingPathComponent("logs", isDirectory: true),
            transcriptsProvider: { library.current }
        )
    }

    private func writeFailedAudio(in meetings: URL) throws -> (mic: URL, system: URL) {
        let folder = meetings.appendingPathComponent("audio/Failed_2026-12-09_10-00-00_audio", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let mic = folder.appendingPathComponent("mic.wav")
        let system = folder.appendingPathComponent("system.wav")
        try Data("mic".utf8).write(to: mic)
        try Data("system".utf8).write(to: system)
        return (mic, system)
    }

    func testRetryAfterMoveFindsTheAudioInTheNewLibrary() throws {
        let oldMeetings = root.appendingPathComponent("OldLibrary/meetings", isDirectory: true)
        let newMeetings = root.appendingPathComponent("NewLibrary/meetings", isDirectory: true)
        let library = LibraryChoice(oldMeetings)
        let original = try writeFailedAudio(in: oldMeetings)
        let manager = FailedTranscriptionManager(paths: paths(launchMeetings: oldMeetings, library: library))
        let id = UUID()
        XCTAssertTrue(manager.addFailedTranscription(
            id: id, micAudioURL: original.mic, systemAudioURL: original.system, errorMessage: "Synthetic failure"
        ))

        // Move: copy into the new library, switch, then remove the originals.
        let moved = try writeFailedAudio(in: newMeetings)
        library.current = newMeetings
        try FileManager.default.removeItem(at: original.mic.deletingLastPathComponent())

        let healed = try XCTUnwrap(manager.healMissingAudioReferencesForRetry(id: id))

        XCTAssertTrue(healed.audioFilesExist())
        XCTAssertEqual(healed.micAudioURL.standardizedFileURL.resolvingSymlinksInPath(),
                       moved.mic.standardizedFileURL.resolvingSymlinksInPath())
        XCTAssertEqual(healed.systemAudioURL?.standardizedFileURL.resolvingSymlinksInPath(),
                       moved.system.standardizedFileURL.resolvingSymlinksInPath())
        XCTAssertEqual(manager.failedTranscriptions.map(\.id), [id])

        // The healed row is what a relaunch on the new library reads back.
        let relaunched = FailedTranscriptionManager(paths: paths(launchMeetings: newMeetings, library: library))
        XCTAssertEqual(relaunched.failedTranscriptions.first?.audioFilesExist(), true)
    }

    func testRetryWhileTheOldLibraryIsOfflineKeepsTheRow() throws {
        let customMeetings = root.appendingPathComponent("ExternalDrive/meetings", isDirectory: true)
        let defaultMeetings = root.appendingPathComponent("DefaultLibrary/meetings", isDirectory: true)
        let library = LibraryChoice(customMeetings)
        let original = try writeFailedAudio(in: customMeetings)
        let manager = FailedTranscriptionManager(paths: paths(launchMeetings: customMeetings, library: library))
        let id = UUID()
        XCTAssertTrue(manager.addFailedTranscription(
            id: id, micAudioURL: original.mic, systemAudioURL: original.system, errorMessage: "Synthetic failure"
        ))

        // The drive goes away; the host falls back to its default library.
        try FileManager.default.removeItem(at: customMeetings.deletingLastPathComponent())
        library.current = defaultMeetings

        XCTAssertThrowsError(try manager.healMissingAudioReferencesForRetry(id: id))
        XCTAssertEqual(manager.failedTranscriptions.map(\.id), [id])
    }

    func testFailedMeetingArchivedAfterASwitchIsAccepted() throws {
        let oldMeetings = root.appendingPathComponent("OldLibrary/meetings", isDirectory: true)
        let newMeetings = root.appendingPathComponent("NewLibrary/meetings", isDirectory: true)
        let library = LibraryChoice(oldMeetings)
        let manager = FailedTranscriptionManager(paths: paths(launchMeetings: oldMeetings, library: library))

        library.current = newMeetings
        let archived = try writeFailedAudio(in: newMeetings)

        XCTAssertTrue(manager.addFailedTranscription(
            micAudioURL: archived.mic, systemAudioURL: archived.system, errorMessage: "Synthetic failure"
        ))
    }
}
