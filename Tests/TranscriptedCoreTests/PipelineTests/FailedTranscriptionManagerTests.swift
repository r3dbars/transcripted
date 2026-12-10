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
