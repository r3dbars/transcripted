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
            let pending = try isolatedPendingAudioRoot().appendingPathComponent(id.uuidString, isDirectory: true)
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
    runSuite("Deleting one of two transcripts with the same ID leaves the other its private audio") {
        withTemporaryHomeMeetingDeletionLibrary { root in
            let original = root.appendingPathComponent("Meeting.md")
            let copy = root.appendingPathComponent("Meeting (conflicted copy).md")
            try writeDeletionMeeting(title: "Synthetic", transcriptURL: original)
            try FileManager.default.copyItem(at: original, to: copy)
            let id = UUID(uuidString: try TranscriptFrontmatter.readValues(from: original)!["transcript_id"]!)!
            let pending = try isolatedPendingAudioRoot().appendingPathComponent(id.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: pending) }
            let track = pending.appendingPathComponent("microphone.wav")
            try Data([1]).write(to: track)
            let fm = try FixtureTrashFileManager(meetingsRoot: root, pending: pending)
            fm.unreadable = root
            do {
                _ = try HomeMeetingDeletion.trash(deletionItem(copy), fileManager: fm)
                assertTrue(false, "an unreadable library can't show who else needs the audio")
            } catch HomeMeetingDeletionError.libraryUnreadable { }
            assertTrue(fm.fileExists(atPath: copy.path) && fm.fileExists(atPath: track.path), "so nothing is deleted")
            fm.unreadable = nil
            // Neither can a file that won't open, whichever one is deleted.
            try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: original.path)
            for chosen in [copy, original] {
                do {
                    _ = try HomeMeetingDeletion.trash(deletionItem(chosen), fileManager: fm)
                    assertTrue(false, "deleting needs both transcripts readable")
                } catch HomeMeetingDeletionError.libraryUnreadable { }
            }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: original.path)
            assertTrue(fm.fileExists(atPath: copy.path) && fm.fileExists(atPath: track.path), "nothing moved")
            _ = try HomeMeetingDeletion.trash(deletionItem(copy), fileManager: fm)
            assertFalse(fm.fileExists(atPath: copy.path), "the chosen copy goes")
            assertTrue(fm.fileExists(atPath: original.path), "the original isn't mistaken for a duplicate recording")
            assertTrue(fm.fileExists(atPath: track.path), "and keeps its audio")
            _ = try HomeMeetingDeletion.trash(deletionItem(original), fileManager: fm)
            assertFalse(fm.fileExists(atPath: track.path), "the audio goes with the last transcript")
        }
    }
    runSuite("Deleting a meeting never trashes an unrelated folder behind a symlink") {
        for parent in [{ $0.deletingLastPathComponent() }, { $0 }] as [(URL) -> URL] {
            withTemporaryHomeMeetingDeletionLibrary { root in
                let transcript = root.appendingPathComponent("Meeting.md")
                try writeDeletionMeeting(title: "Synthetic", transcriptURL: transcript)
                let id = UUID(uuidString: try TranscriptFrontmatter.readValues(from: transcript)!["transcript_id"]!)!
                let pending = try isolatedPendingAudioRoot().appendingPathComponent(id.uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: pending) }
                let track = pending.appendingPathComponent("microphone.wav")
                try Data([1]).write(to: track)
                // Beside the library or in it, but always inside the fixture, so only the plan protects it.
                let outside = parent(root).appendingPathComponent("notes", isDirectory: true)
                let notes = outside.appendingPathComponent("Meeting_audio/notes.txt")
                try FileManager.default.createDirectory(at: notes.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data([1]).write(to: notes)
                try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("audio"), withDestinationURL: outside)
                let fm = try FixtureTrashFileManager(meetingsRoot: root, pending: pending)
                _ = try HomeMeetingDeletion.trash(deletionItem(transcript), fileManager: fm)
                assertTrue(fm.fileExists(atPath: notes.path), "files that aren't the meeting's stay")
                assertFalse(fm.fileExists(atPath: track.path), "its private audio still goes to Trash")
            }
        }
    }
    runSuite("Deleting a meeting takes its empty audio folder but not one with someone's files") {
        for (file, stays) in [("notes.txt", true), (".personal.wav", true), (".microphone-\(UUID().uuidString).m4a", false), (nil, false)] as [(String?, Bool)] {
            withTemporaryHomeMeetingDeletionLibrary { root in
                let transcript = root.appendingPathComponent("Meeting.md")
                try writeDeletionMeeting(title: "Synthetic", transcriptURL: transcript)
                let id = UUID(uuidString: try TranscriptFrontmatter.readValues(from: transcript)!["transcript_id"]!)!
                let pending = try isolatedPendingAudioRoot().appendingPathComponent(id.uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: pending) }
                try Data([1]).write(to: pending.appendingPathComponent("microphone.wav"))
                let folder = root.appendingPathComponent("audio/Meeting_audio", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                if let file { try Data([1]).write(to: folder.appendingPathComponent(file)) }
                let fm = try FixtureTrashFileManager(meetingsRoot: root, pending: pending)
                _ = try HomeMeetingDeletion.trash(deletionItem(transcript), fileManager: fm)
                assertEqual(fm.fileExists(atPath: folder.path), stays, "folder holding \(file ?? "nothing")")
                assertFalse(fm.fileExists(atPath: pending.path), "the private audio goes to Trash")
            }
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

private func deletionItem(_ transcript: URL) -> RecentMeetingItem {
    RecentMeetingItem(
        title: "Synthetic", date: Date(), startDate: nil, endDate: nil,
        transcriptURL: transcript, audio: nil, speakerStatus: .ready
    )
}

/// Moves "trashed" items into a folder inside the fixture root, so these
/// tests never touch the user's Trash. Restore still uses real moves.
private final class FixtureTrashFileManager: FileManager, @unchecked Sendable {
    private let rootPath: String
    private let trashDirectory: URL

    private let pending: URL?
    /// A folder whose listing fails, like a network library that dropped out.
    var unreadable: URL?

    override func contentsOfDirectory(
        at url: URL, includingPropertiesForKeys keys: [URLResourceKey]?, options mask: DirectoryEnumerationOptions = []
    ) throws -> [URL] {
        if url.standardizedFileURL.path == unreadable?.standardizedFileURL.path { throw CocoaError(.fileReadUnknown) }
        return try super.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: mask)
    }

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
