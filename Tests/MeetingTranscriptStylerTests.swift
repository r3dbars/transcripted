import Foundation

func testMeetingTranscriptStyler() {
    runSuite("MeetingTranscriptStylerTests") {
        testMeetingTranscriptStylerFailsClosedOnUnparseableBody()
        testMeetingTranscriptStylerRenamesRetainedAudioDirectory()
        testMeetingTranscriptStylerAvoidsAudioDirectoryCollisions()
        testMeetingTranscriptStylerRestrictsRewrittenTranscript()
    }
}

private func testMeetingTranscriptStylerFailsClosedOnUnparseableBody() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Call_2026-04-07_09-14-00.md")
    let raw = """
    ---
    date: "2026-04-07"
    time: "09:14:00"
    duration: "12:30"
    total_word_count: "42"
    mic_utterances: "1"
    system_utterances: "1"
    ---

    ## Full Transcript

    Transcript text in a shape the entry parser does not understand.
    More lines that must survive the restyle pass untouched.
    """
    try? raw.write(to: transcriptURL, atomically: true, encoding: .utf8)

    let styled = MeetingTranscriptStyler.restyleTranscript(at: transcriptURL)
    let updated = try? String(contentsOf: transcriptURL, encoding: .utf8)

    assertEqual(styled.url, transcriptURL, "Unparseable transcripts should keep their original path")
    assertEqual(updated, raw, "Unparseable transcript bodies must never be rewritten")
    assertFalse(
        updated?.contains("_No transcript captured._") == true,
        "Unparseable transcript bodies must not be replaced with the empty placeholder"
    )
}

private func testMeetingTranscriptStylerRenamesRetainedAudioDirectory() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let originalStem = "Call_2026-04-07_09-14-00"
    let transcriptURL = directory.appendingPathComponent("\(originalStem).md")
    let audioRoot = directory.appendingPathComponent("audio", isDirectory: true)
    let audioDirectory = audioRoot.appendingPathComponent("\(originalStem)_audio", isDirectory: true)
    let micURL = audioDirectory.appendingPathComponent("microphone.wav")
    try? FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: micURL.path, contents: Data("mic".utf8))
    try? sampleMeetingTranscript().write(to: transcriptURL, atomically: true, encoding: .utf8)

    let styled = MeetingTranscriptStyler.restyleTranscript(at: transcriptURL)
    let styledAudioDirectory = audioRoot.appendingPathComponent("2026-04-07 Meeting with Alex_audio", isDirectory: true)

    assertEqual(styled.url.lastPathComponent, "2026-04-07 Meeting with Alex.md", "Styler should still rename the transcript")
    assertTrue(FileManager.default.fileExists(atPath: styledAudioDirectory.path), "Retained audio directory should follow the transcript rename")
    assertTrue(FileManager.default.fileExists(atPath: styledAudioDirectory.appendingPathComponent("microphone.wav").path), "Retained audio files should move with the directory")
    assertFalse(FileManager.default.fileExists(atPath: audioDirectory.path), "Original retained audio directory should be replaced")
}

private func testMeetingTranscriptStylerAvoidsAudioDirectoryCollisions() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let originalStem = "Call_2026-04-07_09-14-00"
    let transcriptURL = directory.appendingPathComponent("\(originalStem).md")
    let audioRoot = directory.appendingPathComponent("audio", isDirectory: true)
    let originalAudioDirectory = audioRoot.appendingPathComponent("\(originalStem)_audio", isDirectory: true)
    let existingAudioDirectory = audioRoot.appendingPathComponent("2026-04-07 Meeting with Alex_audio", isDirectory: true)
    let movedAudioDirectory = audioRoot.appendingPathComponent("2026-04-07 Meeting with Alex 2_audio", isDirectory: true)
    try? FileManager.default.createDirectory(at: originalAudioDirectory, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: existingAudioDirectory, withIntermediateDirectories: true)
    FileManager.default.createFile(
        atPath: originalAudioDirectory.appendingPathComponent("microphone.wav").path,
        contents: Data("mic".utf8)
    )
    try? sampleMeetingTranscript().write(to: transcriptURL, atomically: true, encoding: .utf8)

    let styled = MeetingTranscriptStyler.restyleTranscript(at: transcriptURL)

    assertEqual(styled.url.lastPathComponent, "2026-04-07 Meeting with Alex 2.md", "Styler should avoid transcript/audio collisions together")
    assertTrue(FileManager.default.fileExists(atPath: movedAudioDirectory.path), "Audio directory should keep the matching transcript stem")
    assertTrue(
        FileManager.default.fileExists(atPath: movedAudioDirectory.appendingPathComponent("microphone.wav").path),
        "Retained audio should move to the collision-free matching directory"
    )
    assertTrue(FileManager.default.fileExists(atPath: existingAudioDirectory.path), "Existing audio directory should not be overwritten")
}

private func testMeetingTranscriptStylerRestrictsRewrittenTranscript() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Call_2026-04-07_09-14-00.md")
    try? sampleMeetingTranscript().write(to: transcriptURL, atomically: true, encoding: .utf8)
    try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: transcriptURL.path)

    let styled = MeetingTranscriptStyler.restyleTranscript(at: transcriptURL)

    assertEqual(
        meetingTranscriptStylerFilePermissions(of: styled.url),
        NSNumber(value: 0o600),
        "rewriting a transcript should restore owner-only permissions"
    )
}

private func sampleMeetingTranscript() -> String {
    """
    ---
    date: "2026-04-07"
    time: "09:14:00"
    duration: "12:30"
    total_word_count: "42"
    mic_utterances: "1"
    system_utterances: "1"
    ---

    ## Full Transcript

    **[00:00] [Mic/You]**
    Thanks for making time today.

    **[00:04] [System/Alex]**
    Happy to help. Let's get started.
    """
}

private func makeTemporaryTestDirectory() -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MeetingTranscriptStylerTests-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func meetingTranscriptStylerFilePermissions(of url: URL) -> NSNumber? {
    let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
    return attributes?[.posixPermissions] as? NSNumber
}
