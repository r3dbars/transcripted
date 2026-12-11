import XCTest
@testable import TranscriptedCore

@available(macOS 14.0, *)
@MainActor
final class FailedTranscriptionManagerTests: XCTestCase {
    var testRoot: URL!

    override func setUpWithError() throws {
        testRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
            "TranscriptedFailedQueueTests-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: testRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let testRoot {
            guard testRoot.deletingLastPathComponent().standardizedFileURL
                    == FileManager.default.temporaryDirectory.standardizedFileURL,
                  testRoot.lastPathComponent.hasPrefix("TranscriptedFailedQueueTests-") else {
                XCTFail("Refusing to remove a fixture outside its owned temporary root")
                return
            }
            try FileManager.default.removeItem(at: testRoot)
        }
        testRoot = nil
    }

    func testCorruptQueueIsBackedUpEvenWhenAnOlderBackupExists() throws {
        let paths = makePaths(root: testRoot)
        let stateDir = paths.failedQueue.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.audioCaptures, withIntermediateDirectories: true)
        let olderCorrupt = Data("older-corrupt-queue".utf8)
        let newerCorrupt = Data("newer-corrupt-queue".utf8)
        try olderCorrupt.write(to: stateDir.appendingPathComponent("failed_transcriptions_backup.json"))
        try newerCorrupt.write(to: paths.failedQueue)
        let micURL = paths.audioCaptures.appendingPathComponent("safe-mic.wav")
        FileManager.default.createFile(atPath: micURL.path, contents: Data("mic".utf8))

        let manager = FailedTranscriptionManager(paths: paths)
        XCTAssertTrue(manager.addFailedTranscription(
            micAudioURL: micURL,
            systemAudioURL: nil,
            errorMessage: "Temporary transcription failure"
        ))

        let saved = try FileManager.default.contentsOfDirectory(at: stateDir, includingPropertiesForKeys: nil)
            .map { try Data(contentsOf: $0) }
        XCTAssertTrue(saved.contains(olderCorrupt))
        XCTAssertTrue(saved.contains(newerCorrupt))
    }

    // MARK: - Out-of-Sandbox Path Refusal

    func testInitRejectsOutOfSandboxAudioPathsAndRewritesQueue() throws {
        let paths = makePaths(root: testRoot)
        try FileManager.default.createDirectory(at: paths.audioCaptures, withIntermediateDirectories: true)

        let safeMicURL = paths.audioCaptures.appendingPathComponent("safe-mic.wav")
        let safeSystemURL = paths.audioCaptures.appendingPathComponent("safe-system.wav")
        FileManager.default.createFile(atPath: safeMicURL.path, contents: Data("mic".utf8))
        FileManager.default.createFile(atPath: safeSystemURL.path, contents: Data("system".utf8))
        let traversalTargetURL = testRoot.appendingPathComponent("outside.wav")
        FileManager.default.createFile(atPath: traversalTargetURL.path, contents: Data("outside".utf8))
        let traversalMicURL = URL(fileURLWithPath: paths.audioCaptures.path + "/../../outside.wav")
        let documentsURL = testRoot.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: documentsURL, withIntermediateDirectories: true)
        let homeFileURL = documentsURL.appendingPathComponent("foo.wav")
        FileManager.default.createFile(atPath: homeFileURL.path, contents: Data("home".utf8))

        let safeEntry = FailedTranscription(
            id: UUID(), timestamp: Date(timeIntervalSince1970: 1_000),
            micAudioURL: safeMicURL, systemAudioURL: safeSystemURL,
            errorMessage: "Temporary transcription failure"
        )
        let unsafeEntries = [
            FailedTranscription(id: UUID(), timestamp: Date(timeIntervalSince1970: 2_000),
                                micAudioURL: URL(fileURLWithPath: "/tmp/transcripted-unsafe-mic.wav"),
                                systemAudioURL: nil, errorMessage: "Temporary transcription failure"),
            FailedTranscription(id: UUID(), timestamp: Date(timeIntervalSince1970: 3_000),
                                micAudioURL: safeMicURL,
                                systemAudioURL: URL(fileURLWithPath: "/tmp/transcripted-unsafe-system.wav"),
                                errorMessage: "Temporary transcription failure"),
            FailedTranscription(id: UUID(), timestamp: Date(timeIntervalSince1970: 4_000),
                                micAudioURL: traversalMicURL, systemAudioURL: nil,
                                errorMessage: "Temporary transcription failure"),
            FailedTranscription(id: UUID(), timestamp: Date(timeIntervalSince1970: 5_000),
                                micAudioURL: homeFileURL, systemAudioURL: nil,
                                errorMessage: "Temporary transcription failure"),
        ]
        try writeQueue([safeEntry] + unsafeEntries, to: paths)

        let manager = FailedTranscriptionManager(paths: paths)
        XCTAssertEqual(manager.failedTranscriptions, [safeEntry])
        let persisted = try JSONDecoder.iso8601.decode([FailedTranscription].self, from: Data(contentsOf: paths.failedQueue))
        XCTAssertEqual(persisted, [safeEntry])
    }

    func testAddFailedTranscriptionRejectsOutOfSandboxAndSiblingPaths() throws {
        let paths = makePaths(root: testRoot)
        try FileManager.default.createDirectory(at: paths.audioCaptures, withIntermediateDirectories: true)
        let safeMicURL = paths.audioCaptures.appendingPathComponent("safe-mic.wav")
        FileManager.default.createFile(atPath: safeMicURL.path, contents: Data("mic".utf8))

        let manager = FailedTranscriptionManager(paths: paths)
        XCTAssertFalse(manager.addFailedTranscription(
            micAudioURL: URL(fileURLWithPath: "/tmp/transcripted-unsafe-mic.wav"),
            systemAudioURL: nil, errorMessage: "Temporary transcription failure"
        ))
        XCTAssertFalse(manager.addFailedTranscription(
            micAudioURL: safeMicURL,
            systemAudioURL: URL(fileURLWithPath: "/tmp/transcripted-unsafe-system.wav"),
            errorMessage: "Temporary transcription failure"
        ))
        XCTAssertTrue(manager.failedTranscriptions.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.failedQueue.path))

        // Retained meeting-audio archive is allowed; sibling captures/audio is not.
        let archiveDir = paths.transcripts.appendingPathComponent("audio/Failed_Call_audio", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        let archivedMic = archiveDir.appendingPathComponent("microphone.wav")
        FileManager.default.createFile(atPath: archivedMic.path, contents: Data("mic".utf8))
        XCTAssertTrue(manager.addFailedTranscription(
            micAudioURL: archivedMic, systemAudioURL: nil, errorMessage: "Temporary transcription failure"
        ))

        let siblingURL = paths.transcripts.deletingLastPathComponent().appendingPathComponent("audio/sibling.wav")
        try FileManager.default.createDirectory(at: siblingURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: siblingURL.path, contents: Data("sibling".utf8))
        XCTAssertFalse(manager.addFailedTranscription(
            micAudioURL: siblingURL, systemAudioURL: nil, errorMessage: "Temporary transcription failure"
        ))
        XCTAssertEqual(manager.failedTranscriptions.map(\.micAudioURL), [archivedMic])
    }

    // MARK: - Memory Rollback on Persistence Failure

    func testAddAndUpdateRollBackMemoryWhenPersistenceFails() throws {
        let paths = makePaths(root: testRoot)
        try FileManager.default.createDirectory(at: paths.audioCaptures, withIntermediateDirectories: true)
        let firstMicURL = paths.audioCaptures.appendingPathComponent("first-mic.wav")
        let mergedMicURL = paths.audioCaptures.appendingPathComponent("merged-mic.wav")
        FileManager.default.createFile(atPath: firstMicURL.path, contents: Data("mic".utf8))
        FileManager.default.createFile(atPath: mergedMicURL.path, contents: Data("merged".utf8))

        // Blocking queue path with a directory makes add fail and roll back.
        let blockedManager = FailedTranscriptionManager(paths: paths)
        try FileManager.default.createDirectory(at: paths.failedQueue, withIntermediateDirectories: true)
        XCTAssertFalse(blockedManager.addFailedTranscription(
            micAudioURL: firstMicURL, systemAudioURL: nil, errorMessage: "Temporary transcription failure"
        ))
        XCTAssertTrue(blockedManager.failedTranscriptions.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstMicURL.path))
        try FileManager.default.removeItem(at: paths.failedQueue)

        // Persist one valid row, then block subsequent writes and verify both error + audio updates roll back.
        let manager = FailedTranscriptionManager(paths: paths)
        let failedId = UUID()
        XCTAssertTrue(manager.addFailedTranscription(
            id: failedId, micAudioURL: firstMicURL, systemAudioURL: nil,
            errorMessage: "Initial failure", meetingTitle: "Queue retry"
        ))
        let original = try XCTUnwrap(manager.failedTranscriptions.first)

        try FileManager.default.removeItem(at: paths.failedQueue)
        try FileManager.default.createDirectory(at: paths.failedQueue, withIntermediateDirectories: true)

        XCTAssertFalse(manager.updateFailedTranscriptionError(id: failedId, errorMessage: "Retry failed"))
        XCTAssertEqual(manager.failedTranscriptions.first, original)

        XCTAssertFalse(manager.updateFailedTranscriptionAudio(id: failedId, micAudioURL: mergedMicURL, systemAudioURL: nil))
        XCTAssertEqual(manager.failedTranscriptions.first, original)
    }

    // MARK: - Offline External Library Preservation

    func testLoadKeepsEntryWhenAudioRootIsUnavailableAndDoesNotRewriteQueue() throws {
        let paths = makePaths(root: testRoot)
        let unavailableMicURL = paths.audioCaptures.appendingPathComponent("external-drive-mic.wav")
        let entry = FailedTranscription(
            id: UUID(), timestamp: Date(timeIntervalSince1970: 1_000),
            micAudioURL: unavailableMicURL, systemAudioURL: nil,
            errorMessage: "Temporary transcription failure"
        )
        try writeQueue([entry], to: paths)
        let originalData = try Data(contentsOf: paths.failedQueue)

        let manager = FailedTranscriptionManager(paths: paths)
        XCTAssertEqual(manager.failedTranscriptions, [entry])
        XCTAssertEqual(try Data(contentsOf: paths.failedQueue), originalData)
    }

    func testLoadPreservesOfflineExternalLibraryRowsWhileDroppingProvablyDeletedOnes() throws {
        let paths = makePaths(root: testRoot)
        let offlineDir = URL(fileURLWithPath: "/Volumes/Sweep Test Drive/old-library/meetings/audio/Failed_Budget_Sync_audio", isDirectory: true)
        let offlineRow = FailedTranscription(
            id: UUID(), timestamp: Date(timeIntervalSince1970: 1_000),
            micAudioURL: offlineDir.appendingPathComponent("microphone.wav"),
            systemAudioURL: offlineDir.appendingPathComponent("system_audio.wav"),
            errorMessage: "Temporary transcription failure"
        )
        let reachableOldAudio = testRoot.appendingPathComponent("old-library/meetings/audio", isDirectory: true)
        try FileManager.default.createDirectory(at: reachableOldAudio, withIntermediateDirectories: true)
        let goneRow = FailedTranscription(
            id: UUID(), timestamp: Date(timeIntervalSince1970: 2_000),
            micAudioURL: reachableOldAudio.appendingPathComponent("Gone_Call_audio/microphone.wav"),
            systemAudioURL: nil,
            errorMessage: "Temporary transcription failure"
        )
        try writeQueue([offlineRow, goneRow], to: paths)

        let manager = FailedTranscriptionManager(paths: paths, relocatedAudioFileSystem: .fakeUnmountedVolumes)
        XCTAssertTrue(manager.failedTranscriptions.isEmpty, "out-of-library rows stay hidden until their library is active")
        let persisted = try JSONDecoder.iso8601.decode([FailedTranscription].self, from: Data(contentsOf: paths.failedQueue))
        XCTAssertEqual(persisted.map(\.id), [offlineRow.id], "offline drive row survives while provably deleted row is dropped")
    }

    func testOfflineLibraryRowDoesNotBlockSavingAnotherRowsHeal() throws {
        let paths = makePaths(root: testRoot)
        try FileManager.default.createDirectory(at: paths.audioCaptures, withIntermediateDirectories: true)
        let missingMicURL = paths.audioCaptures.appendingPathComponent("meeting-mic.wav")
        let mergedSiblingURL = paths.audioCaptures.appendingPathComponent("meeting-mic_merged.wav")
        FileManager.default.createFile(atPath: mergedSiblingURL.path, contents: Data("merged".utf8))
        let healable = FailedTranscription(
            id: UUID(), timestamp: Date(timeIntervalSince1970: 2_000),
            micAudioURL: missingMicURL, systemAudioURL: nil,
            errorMessage: "Recording stop timed out"
        )
        let offlineDir = URL(fileURLWithPath: "/Volumes/Sweep Test Drive/old-library/meetings/audio/Failed_Budget_Sync_audio", isDirectory: true)
        let offlineRow = FailedTranscription(
            id: UUID(), timestamp: Date(timeIntervalSince1970: 1_000),
            micAudioURL: offlineDir.appendingPathComponent("microphone.wav"),
            systemAudioURL: nil, errorMessage: "Temporary transcription failure"
        )
        try writeQueue([offlineRow, healable], to: paths)

        _ = FailedTranscriptionManager(paths: paths, relocatedAudioFileSystem: .fakeUnmountedVolumes)

        let persisted = try JSONDecoder.iso8601.decode([FailedTranscription].self, from: Data(contentsOf: paths.failedQueue))
        XCTAssertEqual(persisted.first(where: { $0.id == healable.id })?.micAudioURL, mergedSiblingURL)
        XCTAssertTrue(persisted.contains(where: { $0.id == offlineRow.id }), "offline row stays durable")
    }

    // MARK: - Legacy JSON Decode

    func testFailedTranscriptionDecodesLegacyJSONMissingOptionalFields() throws {
        let modern = FailedTranscription(
            id: UUID(), timestamp: Date(timeIntervalSince1970: 1_000),
            micAudioURL: testRoot.appendingPathComponent("mic.wav"),
            systemAudioURL: testRoot.appendingPathComponent("system.wav"),
            errorMessage: "No speech detected",
            errorKind: .noSpeechDetected,
            splitLocalSpeakers: true
        )
        let encoded = try JSONEncoder.iso8601.encode(modern)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNotNil(object["errorKind"])
        XCTAssertEqual(object["splitLocalSpeakers"] as? Bool, true)
        object.removeValue(forKey: "errorKind")
        object.removeValue(forKey: "splitLocalSpeakers")

        let legacyData = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder.iso8601.decode(FailedTranscription.self, from: legacyData)

        XCTAssertNil(decoded.errorKind, "pre-field rows must decode errorKind as nil")
        XCTAssertFalse(decoded.splitLocalSpeakers, "pre-field rows must default splitLocalSpeakers to false")
        XCTAssertEqual(decoded.errorMessage, "No speech detected")
        XCTAssertTrue(decoded.isRetryable, "legacy no-speech row falls back to string classification and stays retryable")

        // Manager also loads a legacy queue file missing errorKind without dropping the row.
        let paths = makePaths(root: testRoot)
        try FileManager.default.createDirectory(at: paths.audioCaptures, withIntermediateDirectories: true)
        let micURL = paths.audioCaptures.appendingPathComponent("legacy-mic.wav")
        FileManager.default.createFile(atPath: micURL.path, contents: Data("mic".utf8))
        let queueEntry = FailedTranscription(
            id: UUID(), timestamp: Date(timeIntervalSince1970: 5_000),
            micAudioURL: micURL, systemAudioURL: nil,
            errorMessage: "Empty audio file", errorKind: .emptyAudioFile
        )
        var array = try XCTUnwrap(JSONSerialization.jsonObject(with: try JSONEncoder.iso8601.encode([queueEntry])) as? [[String: Any]])
        array[0].removeValue(forKey: "errorKind")
        try FileManager.default.createDirectory(at: paths.failedQueue.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: array).write(to: paths.failedQueue, options: .atomic)

        let manager = FailedTranscriptionManager(paths: paths)
        XCTAssertEqual(manager.failedTranscriptions.count, 1)
        XCTAssertNil(manager.failedTranscriptions.first?.errorKind)
        XCTAssertTrue(manager.failedTranscriptions.first?.isRetryable ?? false)
    }

    private func writeQueue(_ entries: [FailedTranscription], to paths: CoreStoragePaths) throws {
        try FileManager.default.createDirectory(
            at: paths.failedQueue.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try JSONEncoder.iso8601.encode(entries).write(to: paths.failedQueue, options: .atomic)
    }

    func makePaths(root: URL) -> CoreStoragePaths {
        CoreStoragePaths(
            transcripts: root.appendingPathComponent("captures/meetings", isDirectory: true),
            speakerDB: root.appendingPathComponent("state/speakers.sqlite"),
            statsDB: root.appendingPathComponent("state/stats.sqlite"),
            failedQueue: root.appendingPathComponent("state/failed_transcriptions.json"),
            speakerClips: root.appendingPathComponent("tmp/recordings/speaker_clips", isDirectory: true),
            audioCaptures: root.appendingPathComponent("tmp/recordings", isDirectory: true),
            logs: root.appendingPathComponent("logs", isDirectory: true)
        )
    }
}

extension JSONEncoder {
    static var iso8601: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

extension JSONDecoder {
    static var iso8601: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

extension RelocatedCaptureAudioPolicy.FileSystem {
    /// Nothing under /Volumes is mounted; everything else answers from disk.
    static let fakeUnmountedVolumes = RelocatedCaptureAudioPolicy.FileSystem(
        fileExists: { $0.hasPrefix("/Volumes/") ? false : FileManager.default.fileExists(atPath: $0) },
        directoryExists: { path in
            guard !path.hasPrefix("/Volumes/") else { return false }
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
        },
        isMountPoint: { _ in false },
        isAccessDenied: { _ in false }
    )
}
