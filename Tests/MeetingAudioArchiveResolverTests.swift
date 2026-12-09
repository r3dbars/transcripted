import Foundation

func testMeetingAudioArchiveResolver() {
    runSuite("MeetingAudioArchiveResolverTests") {
        testResolverUsesCanonicalMeetingArtifactAudioDirectory()
        testMeetingArtifactRenamerStripsLeadingDots()
        testMeetingArtifactRenamerFallsBackForAllDots()
        testMeetingArtifactRenamerDatePrefixFormat()
        testMeetingArtifactRenamerPlaceholderTitleNeverStacksDates()
        testResolverKeepsLiveMeetingAudioPairButUsesSinglePlaybackSource()
        testResolverFallsBackToMicrophonePlayback()
        testAttachmentPlaybackPrefersSystemForFailedMeetingAudio()
        testRetainedAudioFactoryPreservesFailedMeetingSources()
        testPlaybackLoadingPolicyUsesDefaultSourceOnly()
        testPlaybackLoadingPolicyUsesSelectedSourceOnly()
        testPlaybackLoadingPolicyPicksTranscriptRowSource()
        testResolverPrefersImportedRecording()
        testResolverUsesPlaybackMixForPlaybackOnlyArchive()
        testResolverPrefersPlaybackMix()
        testResolverFallsBackToPlaybackMixWhenSplitSidecarsAreIncomplete()
        testResolverKeepsRetranscriptionAvailableDuringArtifactRecovery()
        testResolverSurfacesUnreadableRecoveryJournal()
        testResolverReturnsNilWhenAudioIsMissing()
        testRetranscriptionInputMapsLiveSplitStreams()
        testRetranscriptionInputMapsSingleRecording()
    }
}

private func testResolverSurfacesUnreadableRecoveryJournal() {
    let directory = makeMeetingAudioResolverTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Journal Failure.md")
    let recoveryStoreDirectory = directory.appendingPathComponent("recovery", isDirectory: true)
    try? FileManager.default.createDirectory(at: recoveryStoreDirectory, withIntermediateDirectories: true)
    try? Data("not-json".utf8).write(
        to: recoveryStoreDirectory.appendingPathComponent("broken.json")
    )

    var reportedDirectory: URL?
    let observer = NotificationCenter.default.addObserver(
        forName: .meetingArtifactRecoveryJournalUnavailable,
        object: nil,
        queue: nil
    ) { notification in
        reportedDirectory = notification.object as? URL
    }
    defer { NotificationCenter.default.removeObserver(observer) }

    let attachment = MeetingAudioArchiveResolver.attachment(
        forTranscript: transcriptURL,
        recoveryStoreDirectory: recoveryStoreDirectory
    )

    assertNil(attachment, "an unreadable recovery journal must fail closed")
    assertEqual(
        reportedDirectory?.standardizedFileURL,
        recoveryStoreDirectory.standardizedFileURL,
        "an unreadable recovery journal should surface a recovery alert instead of looking like ordinary missing audio"
    )

    reportedDirectory = nil
    let attachments = MeetingAudioArchiveResolver.attachments(
        forTranscripts: [transcriptURL],
        recoveryStoreDirectory: recoveryStoreDirectory
    )
    assertEqual(attachments, [nil], "batch resolution should also fail closed")
    assertEqual(reportedDirectory?.standardizedFileURL, recoveryStoreDirectory.standardizedFileURL,
                "batch resolution should also surface the unreadable journal")
}

private func testResolverKeepsRetranscriptionAvailableDuringArtifactRecovery() {
    let directory = makeMeetingAudioResolverTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let captureID = UUID()
    let sourceTranscriptURL = directory.appendingPathComponent("Imported Meeting.md")
    let targetTranscriptURL = directory.appendingPathComponent("2026-08-11 Imported Meeting.md")
    let unrelatedTranscriptURL = directory.appendingPathComponent("Other Meeting.md")
    let recoveryStoreDirectory = directory.appendingPathComponent("recovery", isDirectory: true)
    let transcript = """
    ---
    capture_id: "\(captureID.uuidString)"
    transcript_id: "\(captureID.uuidString)"
    capture_type: meeting
    title: "Imported Meeting"
    ---

    # Imported Meeting
    """

    do {
        try transcript.write(to: sourceTranscriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: recoveryStoreDirectory, withIntermediateDirectories: true)
        let countingFileManager = RecoveryJournalCountingFileManager(journal: recoveryStoreDirectory)
        let results = [unrelatedTranscriptURL, sourceTranscriptURL, targetTranscriptURL]
        let emptyAttachments = MeetingAudioArchiveResolver.attachments(
            forTranscripts: results,
            recoveryStoreDirectory: recoveryStoreDirectory,
            fileManager: countingFileManager
        )
        assertEqual(emptyAttachments, [nil, nil, nil], "an empty journal leaves missing audio unresolved")
        assertEqual(countingFileManager.journalReads, 1, "a result set should list an empty journal only once")

        let sourceAudioDirectory = MeetingAudioArchiveResolver.archiveDirectory(
            forTranscript: sourceTranscriptURL
        )
        let targetAudioDirectory = MeetingAudioArchiveResolver.archiveDirectory(
            forTranscript: targetTranscriptURL
        )
        try FileManager.default.createDirectory(at: sourceAudioDirectory, withIntermediateDirectories: true)
        try Data("imported".utf8).write(
            to: sourceAudioDirectory.appendingPathComponent("recording.m4a")
        )
        _ = try MeetingArtifactRecoveryStore.prepare(
            sourceTranscriptURL: sourceTranscriptURL,
            targetTranscriptURL: targetTranscriptURL,
            hadSourceAudio: true,
            directory: recoveryStoreDirectory
        )
        try FileManager.default.moveItem(at: sourceAudioDirectory, to: targetAudioDirectory)

        let attachment = MeetingAudioArchiveResolver.attachment(
            forTranscript: sourceTranscriptURL,
            recoveryStoreDirectory: recoveryStoreDirectory
        )
        assertEqual(
            attachment?.directoryURL,
            targetAudioDirectory,
            "recovery should resolve retained audio at the journaled target stem"
        )
        assertEqual(
            attachment?.retranscriptionInput?.systemURL.lastPathComponent,
            "recording.m4a",
            "re-transcription should stay available while transcript and audio stems recover"
        )
        let refreshedAttachments = MeetingAudioArchiveResolver.attachments(
            forTranscripts: results,
            recoveryStoreDirectory: recoveryStoreDirectory,
            fileManager: countingFileManager
        )
        assertEqual(refreshedAttachments, [nil, attachment, attachment],
                    "the next result set should discover new journal and audio files in row order")
    } catch {
        assertTrue(false,"recovery audio fixture should succeed: \(error)")
    }
}

private final class RecoveryJournalCountingFileManager: FileManager, @unchecked Sendable {
    private let journal: URL
    private let lock = NSLock()
    private var reads = 0

    var journalReads: Int { lock.withLock { reads } }

    init(journal: URL) {
        self.journal = journal
        super.init()
    }

    override func contentsOfDirectory(
        at url: URL,
        includingPropertiesForKeys keys: [URLResourceKey]?,
        options mask: DirectoryEnumerationOptions = []
    ) throws -> [URL] {
        if url == journal {
            lock.withLock { reads += 1 }
        }
        return try super.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: mask)
    }
}

private func testMeetingArtifactRenamerStripsLeadingDots() {
    assertEqual(
        MeetingArtifactRenamer.sanitizedTitleStem(for: "... Quarterly Planning", fallback: "Untitled Meeting"),
        "Quarterly Planning",
        "Meeting title fragments should not create hidden dot-prefixed artifact names"
    )
}

private func testMeetingArtifactRenamerFallsBackForAllDots() {
    assertEqual(
        MeetingArtifactRenamer.sanitizedTitleStem(for: "...", fallback: "Untitled Meeting"),
        "Untitled Meeting",
        "All-dot meeting titles should fall back to a visible artifact name"
    )
}

// Regression guard for the DateFormattingHelper.formatDayStamp consolidation
// (audit 2026-07-08, W1-A5): datePrefix(for:) must keep producing `yyyy-MM-dd`
// in the local timezone identically to the old bespoke DateFormatter.
private func testMeetingArtifactRenamerDatePrefixFormat() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .current
    let components = DateComponents(calendar: calendar, year: 2026, month: 4, day: 7, hour: 9, minute: 15)
    let date = components.date ?? Date(timeIntervalSince1970: 0)

    assertEqual(
        MeetingArtifactRenamer.datePrefix(for: date),
        "2026-04-07",
        "datePrefix should keep the yyyy-MM-dd shape after the DateFormattingHelper migration"
    )
}

private func testMeetingArtifactRenamerPlaceholderTitleNeverStacksDates() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .current
    let date = DateComponents(calendar: calendar, year: 2026, month: 12, day: 9, hour: 9).date ?? Date(timeIntervalSince1970: 0)

    for placeholder in ["???", "...", "  "] {
        assertEqual(
            MeetingArtifactRenamer.fileStem(date: date, title: placeholder, fallback: "2026-12-09 Standup"),
            "2026-12-09 Standup",
            "'\(placeholder)': a dated stem stays as it is, without a second date"
        )
    }
    assertEqual(
        MeetingArtifactRenamer.fileStem(date: date, title: "???", fallback: "Call_2026-12-09_09-00-00"),
        "2026-12-09 Call_2026-12-09_09-00-00",
        "an undated stem still gets the day in front"
    )
    assertEqual(
        MeetingArtifactRenamer.fileStem(date: date, title: "Standup", fallback: "2026-12-09 Old"),
        "2026-12-09 Standup",
        "a usable title still names the file"
    )
}

private func testResolverUsesCanonicalMeetingArtifactAudioDirectory() {
    let transcriptURL = URL(fileURLWithPath: "/tmp/Transcripted Meeting.md", isDirectory: false)

    assertEqual(
        MeetingAudioArchiveResolver.archiveDirectory(forTranscript: transcriptURL).path,
        MeetingArtifactRenamer.audioDirectoryURL(for: transcriptURL).path,
        "Retained-audio playback should use the same archive path convention as meeting renames"
    )
}

private func testResolverKeepsLiveMeetingAudioPairButUsesSinglePlaybackSource() {
    let directory = makeMeetingAudioResolverTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Meeting with Alex.md")
    let audioDirectory = MeetingAudioArchiveResolver.archiveDirectory(forTranscript: transcriptURL)
    try? FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
    FileManager.default.createFile(
        atPath: audioDirectory.appendingPathComponent("microphone.wav").path,
        contents: Data("mic".utf8)
    )
    FileManager.default.createFile(
        atPath: audioDirectory.appendingPathComponent("system_audio.wav").path,
        contents: Data("system".utf8)
    )

    let attachment = MeetingAudioArchiveResolver.attachment(forTranscript: transcriptURL)

    assertNotNil(attachment, "Live meeting audio should resolve")
    assertEqual(
        attachment?.urls.map(\.lastPathComponent),
        ["system_audio.wav", "microphone.wav"],
        "Live meetings should keep both retained source files available"
    )
    assertEqual(
        attachment?.playbackURLs.map(\.lastPathComponent),
        ["system_audio.wav"],
        "Live meeting playback should prefer the clean system track over mic+system echo"
    )
    assertEqual(
        attachment?.playbackURLCandidates.map { $0.map(\.lastPathComponent).joined(separator: "+") },
        ["system_audio.wav", "microphone.wav"],
        "Live meeting playback should offer retained sources without layering them"
    )
    assertEqual(
        attachment?.playbackChoices.map(\.title),
        ["System", "Mic"],
        "Live meeting playback should keep the mic track selectable when system is the default"
    )
    assertTrue(attachment?.isCompositePlayback == false, "Live playback should not layer mic and system audio by default")
}

private func testResolverFallsBackToMicrophonePlayback() {
    let directory = makeMeetingAudioResolverTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("In Room Meeting.md")
    let audioDirectory = MeetingAudioArchiveResolver.archiveDirectory(forTranscript: transcriptURL)
    try? FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
    FileManager.default.createFile(
        atPath: audioDirectory.appendingPathComponent("microphone.wav").path,
        contents: Data("mic".utf8)
    )

    let attachment = MeetingAudioArchiveResolver.attachment(forTranscript: transcriptURL)

    assertEqual(
        attachment?.urls.map(\.lastPathComponent),
        ["microphone.wav"],
        "Mic-only retained audio should still resolve"
    )
    assertEqual(
        attachment?.playbackURLs.map(\.lastPathComponent),
        ["microphone.wav"],
        "Mic-only retained audio should remain playable when system audio is missing"
    )
    assertTrue(attachment?.isCompositePlayback == false, "A mic fallback should stay single-file playback")
}

private func testAttachmentPlaybackPrefersSystemForFailedMeetingAudio() {
    let directory = makeMeetingAudioResolverTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let systemURL = directory.appendingPathComponent("system_audio.wav")
    let micURL = directory.appendingPathComponent("microphone.wav")
    let attachment = MeetingAudioAttachment(
        directoryURL: directory,
        urls: [micURL, systemURL]
    )

    assertEqual(
        attachment.urls.map(\.lastPathComponent),
        ["microphone.wav", "system_audio.wav"],
        "Failed-meeting attachments should preserve all retained source URLs"
    )
    assertEqual(
        attachment.playbackURLs.map(\.lastPathComponent),
        ["system_audio.wav"],
        "Failed-meeting playback should also avoid layering mic and system audio"
    )
    assertEqual(
        attachment.playbackURLCandidates.map { $0.map(\.lastPathComponent).joined(separator: "+") },
        ["system_audio.wav", "microphone.wav"],
        "Failed-meeting playback should offer retained sources without layering them"
    )
    assertEqual(
        attachment.playbackChoices.map(\.title),
        ["System", "Mic"],
        "Failed-meeting playback should keep the mic track selectable when system is the default"
    )
    assertTrue(attachment.isCompositePlayback == false, "Failed-meeting playback should default to one source")
}

private func testRetainedAudioFactoryPreservesFailedMeetingSources() {
    let directory = makeMeetingAudioResolverTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let micURL = directory.appendingPathComponent("microphone.wav")
    let systemURL = directory.appendingPathComponent("system_audio.wav")

    let attachment = MeetingAudioAttachment.retainedAudio(urls: [micURL, systemURL])

    assertNotNil(attachment, "Failed-meeting retained audio should build a playback attachment")
    assertEqual(
        attachment?.directoryURL,
        directory,
        "Failed-meeting retained audio should use the retained audio directory"
    )
    assertEqual(
        attachment?.urls.map(\.lastPathComponent),
        ["microphone.wav", "system_audio.wav"],
        "Failed-meeting retained audio should keep every source for retry/debug access"
    )
    assertEqual(
        attachment?.playbackURLs.map(\.lastPathComponent),
        ["system_audio.wav"],
        "Failed-meeting retained audio should still default to one clean source"
    )
}

private func testPlaybackLoadingPolicyUsesDefaultSourceOnly() {
    let directory = makeMeetingAudioResolverTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let attachment = MeetingAudioAttachment(
        directoryURL: directory,
        urls: [
            directory.appendingPathComponent("microphone.wav"),
            directory.appendingPathComponent("system_audio.wav")
        ]
    )

    let choices = MeetingAudioPlaybackLoadingPolicy.choices(
        for: attachment,
        preferredChoice: nil
    )

    assertEqual(
        choices.map(\.title),
        ["System"],
        "The player should load only the default source instead of compositing mic plus system"
    )
    assertEqual(
        choices.flatMap(\.urls).map(\.lastPathComponent),
        ["system_audio.wav"],
        "Default playback should not hand both retained files to NSSound"
    )
}

private func testPlaybackLoadingPolicyPicksTranscriptRowSource() {
    let directory = makeMeetingAudioResolverTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let split = MeetingAudioAttachment(
        directoryURL: directory,
        urls: [
            directory.appendingPathComponent("microphone.wav"),
            directory.appendingPathComponent("system_audio.wav")
        ]
    )
    assertEqual(
        MeetingAudioPlaybackLoadingPolicy.rowChoice(in: split, rowSourceStem: "microphone")?.title,
        "Mic",
        "Before the Mix exists, clicking a You/Mic row should play the mic track, not System"
    )
    assertEqual(
        MeetingAudioPlaybackLoadingPolicy.rowChoice(in: split, rowSourceStem: "system_audio")?.title,
        "System",
        "A System row should play the system track"
    )
    assertEqual(
        MeetingAudioPlaybackLoadingPolicy.rowChoice(in: split, rowSourceStem: nil)?.title,
        "System",
        "A row with no channel should keep the default source"
    )

    let mixed = MeetingAudioAttachment(
        directoryURL: directory,
        urls: [
            directory.appendingPathComponent("playback.m4a"),
            directory.appendingPathComponent("microphone.wav"),
            directory.appendingPathComponent("system_audio.wav")
        ]
    )
    assertEqual(
        MeetingAudioPlaybackLoadingPolicy.rowChoice(in: mixed, rowSourceStem: "microphone")?.title,
        "Mix",
        "Once the Mix exists it already holds every speaker, so row clicks keep playing it"
    )

    let micChoice = split.playbackChoices.first { $0.title == "Mic" }
    assertEqual(
        micChoice.map { MeetingAudioPlaybackLoadingPolicy.sourceStem(ofChoiceID: $0.id) },
        "microphone",
        "A picked source should be remembered by its file stem, which survives recompression"
    )
}

private func testPlaybackLoadingPolicyUsesSelectedSourceOnly() {
    let directory = makeMeetingAudioResolverTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let attachment = MeetingAudioAttachment(
        directoryURL: directory,
        urls: [
            directory.appendingPathComponent("microphone.wav"),
            directory.appendingPathComponent("system_audio.wav")
        ]
    )
    let micChoice = attachment.playbackChoices.first { $0.title == "Mic" }

    let choices = MeetingAudioPlaybackLoadingPolicy.choices(
        for: attachment,
        preferredChoice: micChoice
    )

    assertEqual(
        choices.map(\.title),
        ["Mic"],
        "Selecting Mic should not silently switch back to System"
    )
    assertEqual(
        choices.flatMap(\.urls).map(\.lastPathComponent),
        ["microphone.wav"],
        "Selected mic playback should load only the retained mic stream"
    )
}

private func testRetranscriptionInputMapsLiveSplitStreams() {
    let directory = makeMeetingAudioResolverTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Local Room.md")
    let audioDirectory = MeetingAudioArchiveResolver.archiveDirectory(forTranscript: transcriptURL)
    try? FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
    let micURL = audioDirectory.appendingPathComponent("microphone.m4a")
    let systemURL = audioDirectory.appendingPathComponent("system_audio.m4a")
    FileManager.default.createFile(atPath: micURL.path, contents: Data("mic".utf8))
    FileManager.default.createFile(atPath: systemURL.path, contents: Data("system".utf8))

    let input = MeetingAudioArchiveResolver.attachment(forTranscript: transcriptURL)?.retranscriptionInput

    assertEqual(input?.micURL?.lastPathComponent, "microphone.m4a", "Live re-transcription should reuse retained microphone audio")
    assertEqual(input?.systemURL.lastPathComponent, "system_audio.m4a", "Live re-transcription should reuse retained system audio")
}

private func testResolverPrefersImportedRecording() {
    let directory = makeMeetingAudioResolverTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Customer Interview.md")
    let audioDirectory = MeetingAudioArchiveResolver.archiveDirectory(forTranscript: transcriptURL)
    try? FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
    FileManager.default.createFile(
        atPath: audioDirectory.appendingPathComponent("recording.m4a").path,
        contents: Data("imported".utf8)
    )
    FileManager.default.createFile(
        atPath: audioDirectory.appendingPathComponent("system_audio.wav").path,
        contents: Data("system".utf8)
    )

    let attachment = MeetingAudioArchiveResolver.attachment(forTranscript: transcriptURL)

    assertEqual(
        attachment?.urls.map(\.lastPathComponent),
        ["recording.m4a"],
        "Imported recordings should play the original retained recording"
    )
    assertNil(
        attachment?.retranscriptionInput?.micURL,
        "Imported recordings should not invent microphone audio from neighboring files"
    )
    assertEqual(
        attachment?.retranscriptionInput?.systemURL.lastPathComponent,
        "recording.m4a",
        "Imported recordings should re-transcribe the original retained recording"
    )
    assertEqual(
        attachment?.playbackURLs.map(\.lastPathComponent),
        ["recording.m4a"],
        "Imported recordings should keep the same single playback source"
    )
    assertTrue(attachment?.isCompositePlayback == false, "A single imported recording is not composite playback")
}

private func testRetranscriptionInputMapsSingleRecording() {
    let directory = makeMeetingAudioResolverTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Imported Recording.md")
    let audioDirectory = MeetingAudioArchiveResolver.archiveDirectory(forTranscript: transcriptURL)
    try? FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
    let recordingURL = audioDirectory.appendingPathComponent("recording.m4a")
    FileManager.default.createFile(atPath: recordingURL.path, contents: Data("imported".utf8))

    let input = MeetingAudioArchiveResolver.attachment(forTranscript: transcriptURL)?.retranscriptionInput

    assertNil(input?.micURL, "Single-file re-transcription should not invent microphone audio")
    assertEqual(input?.systemURL.lastPathComponent, "recording.m4a", "Single-file re-transcription should use the retained recording")
}

private func testResolverUsesPlaybackMixForPlaybackOnlyArchive() {
    let directory = makeMeetingAudioResolverTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Playback Only.md")
    let audioDirectory = MeetingAudioArchiveResolver.archiveDirectory(forTranscript: transcriptURL)
    try? FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
    FileManager.default.createFile(
        atPath: audioDirectory.appendingPathComponent("playback.m4a").path,
        contents: Data("mix".utf8)
    )

    let attachment = MeetingAudioArchiveResolver.attachment(forTranscript: transcriptURL)

    assertEqual(
        attachment?.urls.map(\.lastPathComponent),
        ["playback.m4a"],
        "Playback-only archives should play the retained playback mix"
    )
    assertNil(attachment?.retranscriptionInput?.micURL, "Playback-only re-transcription should not invent microphone audio")
    assertEqual(
        attachment?.retranscriptionInput?.systemURL.lastPathComponent,
        "playback.m4a",
        "Playback-only archives should still be re-transcribable"
    )
}

private func testResolverPrefersPlaybackMix() {
    let directory = makeMeetingAudioResolverTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Weekly Review.md")
    let audioDirectory = MeetingAudioArchiveResolver.archiveDirectory(forTranscript: transcriptURL)
    try? FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
    FileManager.default.createFile(
        atPath: audioDirectory.appendingPathComponent("playback.m4a").path,
        contents: Data("mix".utf8)
    )
    FileManager.default.createFile(
        atPath: audioDirectory.appendingPathComponent("recording.m4a").path,
        contents: Data("imported".utf8)
    )
    FileManager.default.createFile(
        atPath: audioDirectory.appendingPathComponent("system_audio.m4a").path,
        contents: Data("system".utf8)
    )
    FileManager.default.createFile(
        atPath: audioDirectory.appendingPathComponent("microphone.m4a").path,
        contents: Data("mic".utf8)
    )

    let attachment = MeetingAudioArchiveResolver.attachment(forTranscript: transcriptURL)

    assertEqual(
        attachment?.urls.map(\.lastPathComponent),
        ["playback.m4a"],
        "Playback mixes should win over imported and split-stream audio"
    )
    assertEqual(
        attachment?.retranscriptionInput?.micURL?.lastPathComponent,
        "microphone.m4a",
        "Re-transcription should prefer retained microphone audio even when playback uses the mix"
    )
    assertEqual(
        attachment?.retranscriptionInput?.systemURL.lastPathComponent,
        "system_audio.m4a",
        "Re-transcription should prefer retained system audio even when playback uses the mix"
    )
    assertEqual(
        attachment?.playbackURLs.map(\.lastPathComponent),
        ["playback.m4a"],
        "Playback mixes should remain the default listening source"
    )
    assertTrue(attachment?.isCompositePlayback == false, "A single playback mix is not composite playback")
}

private func testResolverFallsBackToPlaybackMixWhenSplitSidecarsAreIncomplete() {
    let directory = makeMeetingAudioResolverTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let micOnlyTranscriptURL = directory.appendingPathComponent("Partial Mic Split.md")
    let micOnlyAudioDirectory = MeetingAudioArchiveResolver.archiveDirectory(forTranscript: micOnlyTranscriptURL)
    try? FileManager.default.createDirectory(at: micOnlyAudioDirectory, withIntermediateDirectories: true)
    FileManager.default.createFile(
        atPath: micOnlyAudioDirectory.appendingPathComponent("playback.m4a").path,
        contents: Data("mix".utf8)
    )
    FileManager.default.createFile(
        atPath: micOnlyAudioDirectory.appendingPathComponent("microphone.m4a").path,
        contents: Data("mic".utf8)
    )

    let micOnlyAttachment = MeetingAudioArchiveResolver.attachment(forTranscript: micOnlyTranscriptURL)

    assertEqual(
        micOnlyAttachment?.retranscriptionInput?.systemURL.lastPathComponent,
        "playback.m4a",
        "Incomplete split sidecars should not hide playback-mix re-transcription"
    )
    assertNil(
        micOnlyAttachment?.retranscriptionInput?.micURL,
        "Incomplete split sidecars should fall back to the playback mix instead of using a partial split"
    )

    let systemOnlyTranscriptURL = directory.appendingPathComponent("Partial System Split.md")
    let systemOnlyAudioDirectory = MeetingAudioArchiveResolver.archiveDirectory(forTranscript: systemOnlyTranscriptURL)
    try? FileManager.default.createDirectory(at: systemOnlyAudioDirectory, withIntermediateDirectories: true)
    FileManager.default.createFile(
        atPath: systemOnlyAudioDirectory.appendingPathComponent("playback.m4a").path,
        contents: Data("mix".utf8)
    )
    FileManager.default.createFile(
        atPath: systemOnlyAudioDirectory.appendingPathComponent("system_audio.m4a").path,
        contents: Data("system".utf8)
    )

    let systemOnlyAttachment = MeetingAudioArchiveResolver.attachment(forTranscript: systemOnlyTranscriptURL)

    assertEqual(
        systemOnlyAttachment?.retranscriptionInput?.systemURL.lastPathComponent,
        "playback.m4a",
        "System-only split sidecars should not drop the mic side from the playback mix"
    )
    assertNil(systemOnlyAttachment?.retranscriptionInput?.micURL, "Playback fallback should stay single-source")
}

private func testResolverReturnsNilWhenAudioIsMissing() {
    let directory = makeMeetingAudioResolverTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("No Audio.md")

    assertNil(
        MeetingAudioArchiveResolver.attachment(forTranscript: transcriptURL),
        "Missing retained audio should not show playback controls"
    )
}

private func makeMeetingAudioResolverTestDirectory() -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("MeetingAudioArchiveResolverTests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}
