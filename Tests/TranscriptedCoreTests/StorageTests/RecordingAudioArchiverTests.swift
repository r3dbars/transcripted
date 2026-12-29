import XCTest
@testable import TranscriptedCore

final class RecordingAudioArchiverTests: XCTestCase {
    func testStagesBothWAVsOutsideLibraryBeforeScratchCleanup() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let mic = root.appendingPathComponent("mic.WAV")
        let system = root.appendingPathComponent("system.wav")
        try Data([1]).write(to: mic)
        try Data([2]).write(to: system)
        let pending = root.appendingPathComponent("private/\(UUID())", isDirectory: true)
        let archive = try RecordingAudioArchiver.archive(
            micURL: mic, systemURL: system, transcriptURL: root.appendingPathComponent("meeting.md"),
            archiveRoot: root.appendingPathComponent("library/audio"), pendingDirectory: pending
        )
        try fm.removeItem(at: mic)
        try fm.removeItem(at: system)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: archive.directory.path), [])
        XCTAssertEqual(archive.micURL, pending.appendingPathComponent("microphone.wav"))
        XCTAssertEqual(archive.systemURL, pending.appendingPathComponent("system_audio.wav"))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(archive.micURL)), Data([1]))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(archive.systemURL)), Data([2]))
        for url in [archive.micURL, archive.systemURL].compactMap({ $0 }) {
            XCTAssertEqual(try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
        }
    }

    /// Both would convert to `microphone.m4a` in the same folder.
    func testPrivateTrackAvoidsAnOlderRecordingsNameInTheLibrary() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let library = root.appendingPathComponent("audio/meeting_audio", isDirectory: true)
        try fm.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let older = library.appendingPathComponent("microphone.wav")
        try Data([1]).write(to: older)
        let mic = root.appendingPathComponent("mic.wav")
        try Data([2]).write(to: mic)
        let archive = try RecordingAudioArchiver.archive(
            micURL: mic, systemURL: nil, transcriptURL: root.appendingPathComponent("meeting.md"),
            archiveRoot: root.appendingPathComponent("audio"), pendingDirectory: root.appendingPathComponent("private")
        )
        XCTAssertEqual(archive.micURL?.lastPathComponent, "microphone-2.wav")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(archive.micURL)), Data([2]))
        XCTAssertEqual(try Data(contentsOf: older), Data([1]))
    }

    func testRefusesToWriteThroughALinkedPrivateFolder() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let mic = root.appendingPathComponent("mic.wav")
        try Data([1]).write(to: mic)
        let pendingRoot = root.appendingPathComponent("private", isDirectory: true)
        try fm.createSymbolicLink(at: pendingRoot, withDestinationURL: outside)
        XCTAssertThrowsError(try RecordingAudioArchiver.archive(
            micURL: mic, systemURL: nil, transcriptURL: root.appendingPathComponent("meeting.md"),
            archiveRoot: root.appendingPathComponent("audio"),
            pendingDirectory: pendingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        ))
        // Failed meetings keep theirs straight in a private root.
        XCTAssertThrowsError(try RecordingAudioArchiver.archive(
            micURL: mic, systemURL: nil, transcriptURL: root.appendingPathComponent("meeting.md"),
            archiveRoot: pendingRoot, archiveRootIsPrivate: true
        ))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: outside.path), [])
        XCTAssertTrue(fm.fileExists(atPath: mic.path))
    }

    /// Retention and stale cleanup only remove names they know are ours, so an
    /// interrupted copy must use one: `.<stem>-<UUID>.wav`.
    func testInterruptedCopyUsesARemovableTemporaryName() throws {
        let fm = RecordingCopyFileManager()
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("import.mp3")
        try Data([1]).write(to: source)
        _ = try RecordingAudioArchiver.archive(
            micURL: nil, systemURL: source, transcriptURL: root.appendingPathComponent("meeting.md"),
            archiveRoot: root.appendingPathComponent("audio"), fileManager: fm
        )
        let name = try XCTUnwrap(fm.copyDestinations.first).lastPathComponent
        XCTAssertTrue(name.hasPrefix(".recording-") && name.hasSuffix(".wav"), name)
        XCTAssertNotNil(UUID(uuidString: String(name.dropFirst(".recording-".count).dropLast(".wav".count))))
    }
}

private final class RecordingCopyFileManager: FileManager, @unchecked Sendable {
    private(set) var copyDestinations: [URL] = []

    override func copyItem(at srcURL: URL, to dstURL: URL) throws {
        copyDestinations.append(dstURL)
        try super.copyItem(at: srcURL, to: dstURL)
    }
}
