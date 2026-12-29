import Foundation

func testHomeMeetingDeletion() {
    runSuite("Review deletion follows identity after rename and keeps other recordings") {
        withTemporaryHomeMeetingDeletionLibrary { root in
            let original = root.appendingPathComponent("Original.md")
            let renamed = root.appendingPathComponent("Renamed.md")
            let other = root.appendingPathComponent("Other.md")
            try writeDeletionMeeting(title: "Same title", transcriptURL: original)
            try writeDeletionMeeting(title: "Same title", transcriptURL: other)
            let id = UUID(uuidString: try TranscriptFrontmatter.readValues(from: original)!["transcript_id"]!)!
            guard let container = ProcessInfo.processInfo.environment["TRANSCRIPTED_CONTAINER_DIR"],
                  !container.isEmpty,
                  MeetingStoragePaths.pendingAudioRoot.standardizedFileURL.path.hasPrefix(
                    URL(fileURLWithPath: container).standardizedFileURL.path + "/") else {
                throw CocoaError(.fileWriteNoPermission)
            }
            let pending = MeetingStoragePaths.pendingAudioRoot.appendingPathComponent(id.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: pending) }
            let track = pending.appendingPathComponent("microphone.wav")
            try Data([1]).write(to: track)
            try FileManager.default.moveItem(at: original, to: renamed)
            let audio = try writeDeletionAudio(for: renamed, systemBytes: "same", micBytes: "same")
            let otherAudio = try writeDeletionAudio(for: other, systemBytes: "same", micBytes: "same")
            let fm = try FixtureTrashFileManager(meetingsRoot: root, pending: pending)
            let payload = try HomeMeetingDeletion.trashReviewedRecording(
                transcriptURL: original, transcriptID: id, meetingsRoot: root, fileManager: fm)
            defer { HomeMeetingDeletion.restore(payload, fileManager: fm) }
            assertFalse(fm.fileExists(atPath: track.path), "pending WAV moves to Trash")
            assertFalse(FileManager.default.fileExists(atPath: renamed.path), "renamed selected transcript moves to Trash")
            assertFalse(FileManager.default.fileExists(atPath: audio.path), "its audio moves to Trash")
            assertTrue(FileManager.default.fileExists(atPath: other.path), "matching sibling survives")
            assertTrue(FileManager.default.fileExists(atPath: otherAudio.path), "sibling audio survives")
            HomeMeetingDeletion.restore(payload, fileManager: fm)
            assertTrue(fm.fileExists(atPath: track.path), "undo restores pending WAV")
            assertTrue(FileManager.default.fileExists(atPath: renamed.path), "Trash recovery restores transcript")
            assertTrue(FileManager.default.fileExists(atPath: audio.path), "Trash recovery restores audio")
        }
    }
    runSuite("Review deletion refuses a replaced identity and a path outside its library") {
        withTemporaryHomeMeetingDeletionLibrary { root in
            let target = root.appendingPathComponent("Selected.md")
            try writeDeletionMeeting(title: "Synthetic", transcriptURL: target)
            let id = UUID(uuidString: try TranscriptFrontmatter.readValues(from: target)!["transcript_id"]!)!
            let fm = try FixtureTrashFileManager(meetingsRoot: root)
            for (allowedRoot, expectedID) in [(root, UUID()), (root.appendingPathComponent("different-library"), id)] {
                do {
                    let payload = try HomeMeetingDeletion.trashReviewedRecording(
                        transcriptURL: target, transcriptID: expectedID, meetingsRoot: allowedRoot, fileManager: fm)
                    HomeMeetingDeletion.restore(payload, fileManager: fm)
                    assertTrue(false, "wrong identity or root must fail closed")
                } catch HomeMeetingDeletionError.transcriptUnavailable { }
            }
            assertTrue(FileManager.default.fileExists(atPath: target.path), "refusal preserves recording")
        }
    }
}

/// Moves "trashed" items into a folder inside the fixture root, so these
/// tests never touch the user's Trash. Restore still uses real moves.
private final class FixtureTrashFileManager: FileManager, @unchecked Sendable {
    private let rootPath: String
    private let trashDirectory: URL

    private let pending: URL?

    init(meetingsRoot: URL, pending: URL? = nil) throws {
        self.pending = pending
        let root = meetingsRoot.deletingLastPathComponent()
        rootPath = root.standardizedFileURL.resolvingSymlinksInPath().path
        trashDirectory = root.appendingPathComponent("fixture-trash", isDirectory: true)
        super.init()
        try createDirectory(at: trashDirectory, withIntermediateDirectories: true)
    }

    override func trashItem(
        at url: URL,
        resultingItemURL outResultingURL: AutoreleasingUnsafeMutablePointer<NSURL?>?
    ) throws {
        guard url == pending || url.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(rootPath + "/") else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let destination = trashDirectory.appendingPathComponent(UUID().uuidString)
        try moveItem(at: url, to: destination)
        outResultingURL?.pointee = destination as NSURL
    }
}

private func withTemporaryHomeMeetingDeletionLibrary(_ body: (URL) throws -> Void) {
    let fm = FileManager.default
    let root = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
        .appendingPathComponent("build/home-meeting-deletion-tests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let meetingsRoot = root.appendingPathComponent("meetings", isDirectory: true)

    do {
        try fm.createDirectory(at: meetingsRoot, withIntermediateDirectories: true)
        try body(meetingsRoot)
    } catch {
        assertTrue(false,"temporary deletion fixture failed: \(error)")
    }
    try? fm.removeItem(at: root)
}

private func writeDeletionMeeting(
    title: String,
    transcriptURL: URL,
    includeIDs: Bool = true
) throws {
    let id = UUID().uuidString
    var frontmatter: [String] = ["---"]
    if includeIDs {
        frontmatter.append("capture_id: \"\(id)\"")
        frontmatter.append("transcript_id: \"\(id)\"")
    }
    frontmatter.append(contentsOf: [
        "capture_type: meeting",
        "title: \"\(title)\"",
        "date: \"2026-06-05\"",
        "time: \"18:39:20\"",
        "duration: \"0:04\"",
        "total_word_count: 2",
        "mic_utterances: 1",
        "system_utterances: 1",
        "---"
    ])
    let markdown = frontmatter.joined(separator: "\n") + """

    # \(title)

    ## Transcript

    **00:01** [Mic/You]
    Synthetic test.

    **00:02** [System/Remote]
    Synthetic reply.
    """
    try markdown.write(to: transcriptURL, atomically: true, encoding: .utf8)
}

@discardableResult
private func writeDeletionAudio(
    for transcriptURL: URL,
    systemBytes: String,
    micBytes: String
) throws -> URL {
    let audioDirectory = MeetingAudioArchiveResolver.archiveDirectory(forTranscript: transcriptURL)
    try FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
    try Data(systemBytes.utf8).write(to: audioDirectory.appendingPathComponent("system_audio.wav"))
    try Data(micBytes.utf8).write(to: audioDirectory.appendingPathComponent("microphone.wav"))
    return audioDirectory
}
