import Foundation

// "Don't keep" meeting audio: a meeting's audio goes once its transcript is
// final and its speakers are done, and after 7 days whatever happens. Every
// fixture lives in its own temp folder; nothing reads or writes a real
// capture library or the real preferences.

@MainActor
func testMeetingAudioDontKeep() {
    runSuite("Don't keep is a choice, keeps the Never default, and falls back after 7 days") {
        assertEqual(AudioRetentionWindow.allCases.first, .dontKeep, "Don't keep leads the menu, like dictation's")
        assertEqual(AudioRetentionWindow.dontKeep.title, "Don't keep")
        assertEqual(AudioRetentionWindow.dontKeep.days, 7, "audio never piles up past the shortest timed window")
        assertTrue(AudioRetentionWindow.dontKeep.deletesOnceDone)
        assertFalse(AudioRetentionWindow.sevenDays.deletesOnceDone)
        let suite = "MeetingAudioDontKeepTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        assertEqual(AudioStoragePreferences.deleteAudioAfter(userDefaults: defaults), .never, "the default is unchanged")
        AudioStoragePreferences.setDeleteAudioAfter(.dontKeep, userDefaults: defaults)
        assertEqual(AudioStoragePreferences.deleteAudioAfter(userDefaults: defaults), .dontKeep)
    }

    runSuite("Picking Don't keep asks first and says when audio goes") {
        assertTrue(StorageConfirmationPolicy.meetingChoiceNeedsConfirmation(from: .never, to: .dontKeep))
        assertTrue(StorageConfirmationPolicy.meetingChoiceNeedsConfirmation(from: .sevenDays, to: .dontKeep))
        assertFalse(StorageConfirmationPolicy.meetingChoiceNeedsConfirmation(from: .dontKeep, to: .never))
        var prompts = StorageRetentionPrompts()
        assertEqual(prompts.pickMeeting(.dontKeep, current: .never), .none, "nothing applies before the answer")
        assertEqual(prompts.confirmEffect(for: .meetingAudio), .applyMeeting(.dontKeep))
        let states = prompts.states()
        assertEqual(StorageConfirmationPolicy.title(for: .meetingAudio, states: states), "Stop keeping meeting audio?")
        let message = StorageConfirmationPolicy.meetingAudioMessage(for: .dontKeep)
        assertTrue(message.contains("speakers are named"), "the prompt names the trigger")
        assertTrue(message.contains("7 days"), "the prompt names the fallback")
    }

    runSuite("A final transcript with nothing to name is ready") {
        let id = UUID()
        let markdown = DontKeepMarkdown.meeting(id: id, speakers: [.you, .known(UUID())])
        assertEqual(DontKeepMarkdown.readiness(markdown, id: id), .ready, "only You and an already-known voice: nothing to review")
    }

    runSuite("A waiting voice holds the audio until it has a name") {
        let id = UUID(), voice = UUID()
        let markdown = DontKeepMarkdown.meeting(id: id, speakers: [.you, .waiting(voice)])
        assertEqual(DontKeepMarkdown.readiness(markdown, id: id, checked: [voice], unnamed: [voice]), .speakersToName)
        assertEqual(DontKeepMarkdown.readiness(markdown, id: id, checked: [voice], unnamed: []), .ready,
                    "named elsewhere, merged into a named person or deleted: no longer waiting")
        assertEqual(DontKeepMarkdown.readiness(markdown, id: id, checked: [], unnamed: []), .unknown,
                    "a voice nobody checked is never assumed named")
        assertEqual(MeetingDontKeepAudioPolicy.waitingVoiceIDs(in: markdown), [voice])
    }

    runSuite("A waiting row waits while its voice exists, and a failed read never says it's gone") {
        let present = UUID(), gone = UUID(), unreadable = UUID()
        let lookup: (UUID) -> MeetingDontKeepAudioPolicy.SavedVoice = { id in
            id == present ? .present : (id == gone ? .gone : .unknown)
        }
        assertEqual(MeetingDontKeepAudioPolicy.waitingSavedVoices(among: [present, gone], lookup: lookup), [present],
                    "merged into a named person or deleted: no longer waiting")
        assertNil(MeetingDontKeepAudioPolicy.waitingSavedVoices(among: [present, unreadable], lookup: lookup),
                  "one voice nobody could read keeps the whole meeting's audio")
        assertEqual(MeetingDontKeepAudioPolicy.waitingSavedVoices(among: [], lookup: lookup), [], "nothing to ask about")
    }

    runSuite("Only a merge into a named person answers a missing voice") {
        typealias P = MeetingDontKeepAudioPolicy
        assertEqual(P.savedVoice(from: .found), .present)
        assertEqual(P.savedVoice(from: .mergedInto(survivorName: "Avery Quill")), .gone)
        assertEqual(P.savedVoice(from: .mergedInto(survivorName: nil)), .present,
                    "merged into another unnamed voice: still waits on that voice")
        assertEqual(P.savedVoice(from: .mergedInto(survivorName: "  ")), .present)
        assertEqual(P.savedVoice(from: .noRecord), .unknown,
                    "a voice-model switch, weak-voice cleanup or failed read: the 7-day fallback decides")
        assertEqual(P.savedVoice(from: .survivorUnreadable), .unknown)
    }

    runSuite("A voice-model move pauses every retention deletion") {
        withDontKeepFixture { fixture in
            let done = try fixture.addMeeting(stem: "Done", ageDays: 1)
            let stale = try fixture.addMeeting(stem: "Stale", ageDays: 8)
            MeetingAudioStorageManager.setAudioDeletionPaused(true, reason: "test_migration")
            assertEqual(fixture.prune(context: .allNamed), 0)
            assertTrue(done.hasAudio && stale.hasAudio)
            MeetingAudioStorageManager.setAudioDeletionPaused(false, reason: "test_migration")
            assertEqual(fixture.prune(context: .allNamed), 2)
        }
    }

    runSuite("A tentative match nobody confirmed still waits") {
        let id = UUID(), suggestedPerson = UUID()
        // "Is this Dana?": a waiting row pointing at a saved person who has a
        // name. Only the person's answer rewrites it.
        let markdown = DontKeepMarkdown.meeting(id: id, speakers: [.waiting(suggestedPerson)])
        let waiting = MeetingDontKeepAudioPolicy.waitingSavedVoices(among: [suggestedPerson]) { _ in .present }
        assertEqual(DontKeepMarkdown.readiness(markdown, id: id, checked: [suggestedPerson], unnamed: waiting ?? []), .speakersToName)
    }

    runSuite("A skipped call counts as dismissed") {
        let id = UUID(), voice = UUID()
        let markdown = DontKeepMarkdown.meeting(id: id, speakers: [.waiting(voice)])
        assertEqual(DontKeepMarkdown.readiness(markdown, id: id, checked: [voice], unnamed: [voice], skipped: [id.uuidString]), .ready)
    }

    runSuite("A partial, empty or unreadable transcript keeps its audio") {
        let id = UUID()
        assertEqual(DontKeepMarkdown.readiness(DontKeepMarkdown.meeting(id: id, extra: "microphone_audio_unusable: true"), id: id),
                    .transcriptNotFinal, "the system-only partial transcript")
        assertEqual(DontKeepMarkdown.readiness(DontKeepMarkdown.meeting(id: id, body: "_No transcript captured._"), id: id),
                    .transcriptNotFinal)
        assertEqual(DontKeepMarkdown.readiness(DontKeepMarkdown.meeting(id: id, body: ""), id: id), .transcriptNotFinal)
        assertEqual(DontKeepMarkdown.readiness(DontKeepMarkdown.meeting(id: id, body: "[00:01] **You:** "), id: id),
                    .transcriptNotFinal, "a row with no words")
        assertEqual(DontKeepMarkdown.readiness("no frontmatter here", id: id), .transcriptNotFinal)
        assertEqual(DontKeepMarkdown.readiness(DontKeepMarkdown.meeting(id: UUID()), id: id), .unknown, "another meeting's file")
        let malformed = DontKeepMarkdown.meeting(id: id, rawSpeakers: "speakers:\n  - id: \"1\"\n    channel: system\n    source: db_pending")
        assertEqual(DontKeepMarkdown.readiness(malformed, id: id), .unknown, "a waiting row without an id")
        assertEqual(DontKeepMarkdown.readiness(DontKeepMarkdown.meeting(id: id, body: "**00:01**  [System/Speaker 1]\nOlder styled words."), id: id),
                    .ready, "older styled transcripts count when they have words")
        assertEqual(DontKeepMarkdown.readiness(DontKeepMarkdown.meeting(id: id, body: "[00:01] [Mic/You]"), id: id),
                    .transcriptNotFinal, "an older row with only a time and a label has no words")
        assertEqual(DontKeepMarkdown.readiness(DontKeepMarkdown.meeting(id: id, body: "**00:01**  [System/Speaker 1]"), id: id),
                    .transcriptNotFinal, "an older styled header with no text under it")
        assertEqual(DontKeepMarkdown.readiness(DontKeepMarkdown.meeting(id: id, body: "[00:01] [Mic/You] Older raw words."), id: id), .ready)
        assertEqual(DontKeepMarkdown.readiness(DontKeepMarkdown.meeting(id: id, body: "[00:00] **You:** …"), id: id),
                    .transcriptNotFinal, "punctuation alone isn't words")
        assertEqual(DontKeepMarkdown.readiness(DontKeepMarkdown.meeting(id: id, body: "**[00:00] [Mic/You]**"), id: id),
                    .transcriptNotFinal, "a bold legacy header with no text under it")
        assertEqual(DontKeepMarkdown.readiness(DontKeepMarkdown.meeting(id: id, body: "**[00:00] [Mic/You]**\nWords under it."), id: id), .ready)
    }

    runSuite("Don't keep deletes a done meeting's audio and keeps the transcript") {
        withDontKeepFixture { fixture in
            let meeting = try fixture.addMeeting(stem: "Done", audio: ["microphone.m4a", "system_audio.m4a", "playback.wav"])
            let note = meeting.audioDirectory.appendingPathComponent("notes.txt")
            try Data("not audio".utf8).write(to: note)
            assertEqual(fixture.prune(context: .allNamed), 1)
            assertTrue(meeting.audio.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) }, "every managed track goes")
            assertTrue(FileManager.default.fileExists(atPath: meeting.transcript.path), "the transcript stays")
            assertTrue(FileManager.default.fileExists(atPath: note.path), "files Transcripted didn't make stay")
        }
    }

    runSuite("A mic-only meeting and an imported MP3 lose their audio the same way") {
        withDontKeepFixture { fixture in
            let micOnly = try fixture.addMeeting(stem: "Mic only", audio: ["microphone.m4a", "system_audio.wav", "playback.wav"],
                                                 extra: "mic_only: true\nsources: [mic]")
            let ringtone = try fixture.addMeeting(stem: "Imported m4r", audio: ["recording.m4r"],
                                                  extra: "imported_at: \"2027-01-15T08:00:00Z\"")
            let imported = try fixture.addMeeting(stem: "Imported", audio: ["recording.mp3"],
                                                  extra: "imported_at: \"2027-01-15T08:00:00Z\"")
            assertEqual(fixture.prune(context: .allNamed), 3)
            assertFalse(ringtone.hasAudio, "any audio type the importer kept")
            assertFalse(FileManager.default.fileExists(atPath: micOnly.audioDirectory.path), "an emptied folder is removed")
            assertFalse(FileManager.default.fileExists(atPath: imported.audioDirectory.path))
            assertTrue(FileManager.default.fileExists(atPath: micOnly.transcript.path))
            assertTrue(FileManager.default.fileExists(atPath: imported.transcript.path))
        }
    }

    runSuite("A meeting with a voice still to name keeps its audio until it's named") {
        withDontKeepFixture { fixture in
            let voice = UUID()
            let meeting = try fixture.addMeeting(stem: "Waiting", speakers: [.you, .waiting(voice)])
            assertEqual(fixture.prune(context: .unnamed([voice])), 0)
            assertTrue(meeting.hasAudio, "naming needs the audio")
            assertEqual(fixture.prune(context: .allNamed), 1, "deleted as soon as the voice has a name")
            assertFalse(meeting.hasAudio)
        }
    }

    runSuite("Without a safe answer only the 7-day fallback deletes") {
        withDontKeepFixture { fixture in
            let voice = UUID()
            let fresh = try fixture.addMeeting(stem: "Fresh", ageDays: 6, speakers: [.waiting(voice)])
            let done = try fixture.addMeeting(stem: "Done", ageDays: 1)
            let stale = try fixture.addMeeting(stem: "Stale", ageDays: 8, speakers: [.waiting(voice)])
            let unreadable = try fixture.addMeeting(stem: "No people db", ageDays: 1, speakers: [.waiting(voice)])
            assertEqual(fixture.prune(context: nil), 1, "no context: busy, reviewing or migrating")
            assertTrue(fresh.hasAudio && done.hasAudio && unreadable.hasAudio)
            assertFalse(stale.hasAudio, "a never-named meeting goes after 7 days so audio can't pile up")
            assertEqual(fixture.prune(context: .unreadable), 1, "an unreadable people database never counts as named")
            assertTrue(fresh.hasAudio && unreadable.hasAudio)
            assertFalse(done.hasAudio)
        }
    }

    runSuite("Starred meetings and other settings never take the early path") {
        withDontKeepFixture { fixture in
            let starred = try fixture.addMeeting(stem: "Starred", ageDays: 9, extra: "starred: true")
            assertEqual(fixture.prune(context: .allNamed), 0)
            assertTrue(starred.hasAudio, "Keep audio wins over both rules")
            let done = try fixture.addMeeting(stem: "Done", ageDays: 1)
            for window in [AudioRetentionWindow.sevenDays, .thirtyDays, .never] {
                assertEqual(fixture.prune(context: .allNamed, window: window), 0, "\(window.rawValue) keeps a 1-day-old meeting")
                assertTrue(done.hasAudio)
            }
        }
    }

    runSuite("Transcribe again copying its audio holds every retention deletion") {
        withDontKeepFixture { fixture in
            let done = try fixture.addMeeting(stem: "Done", ageDays: 1)
            let stale = try fixture.addMeeting(stem: "Stale", ageDays: 8, speakers: [.waiting(UUID())])
            let held = DontKeepSignal()
            let release = DontKeepSignal()
            let copy = Task.detached {
                await MeetingAudioStorageManager.holdingAudioDeletion {
                    held.fire()
                    release.wait()
                }
            }
            held.wait()
            assertTrue(MeetingAudioStorageManager.isAudioDeletionHeld)
            assertEqual(fixture.prune(context: .allNamed), 0, "neither the early path nor the 7-day fallback runs")
            assertTrue(done.hasAudio && stale.hasAudio, "the copy never loses a track halfway")
            release.fire()
            let finished = DontKeepSignal()
            Task.detached { await copy.value; finished.fire() }
            finished.wait()
            assertFalse(MeetingAudioStorageManager.isAudioDeletionHeld)
            assertEqual(fixture.prune(context: .allNamed), 2, "both go on the next pass")
            assertFalse(done.hasAudio || stale.hasAudio)
        }
    }

    runSuite("A Speakers page edit or a review opening mid-sweep drops the decision") {
        withDontKeepFixture { fixture in
            let voice = UUID()
            let meeting = try fixture.addMeeting(stem: "Undo", speakers: [.waiting(voice)])
            // The lookup said the voice was merged into a named person; an
            // Undo merge starts before the deletion runs.
            let racing = MeetingDontKeepAudioContext(waitingSavedVoices: { _ in
                SpeakerAnswersGeneration.bump()
                return []
            }, skippedCallKeys: [])
            assertEqual(fixture.prune(context: racing), 0)
            assertTrue(meeting.hasAudio, "an answer from before the edit is never carried out")
            assertEqual(fixture.prune(context: .allNamed), 1, "a fresh decision afterwards still deletes")
        }
    }

    runSuite("A skipped call goes even when its voices can't be looked up") {
        withDontKeepFixture { fixture in
            let meeting = try fixture.addMeeting(stem: "Skipped", speakers: [.waiting(UUID())])
            let context = MeetingDontKeepAudioContext(waitingSavedVoices: { _ in nil },
                                                      skippedCallKeys: [meeting.captureID.uuidString])
            assertEqual(fixture.prune(context: context), 1)
            assertFalse(meeting.hasAudio)
        }
    }

    runSuite("Nothing early is deleted while a Speakers page edit is in flight") {
        withDontKeepFixture { fixture in
            let meeting = try fixture.addMeeting(stem: "Editing")
            SpeakerAnswersGeneration.beginEdit()
            assertEqual(fixture.prune(context: .allNamed), 0, "an Undo merge still waiting to run")
            assertTrue(meeting.hasAudio)
            SpeakerAnswersGeneration.endEdit()
            assertEqual(fixture.prune(context: .allNamed), 1)
        }
    }

    runSuite("A voice that appears after the check keeps the audio") {
        withDontKeepFixture { fixture in
            let checkedVoice = UUID(), lateVoice = UUID()
            let meeting = try fixture.addMeeting(stem: "Changed", speakers: [.waiting(checkedVoice)])
            let changed = DontKeepMarkdown.meeting(id: meeting.captureID, speakers: [.waiting(checkedVoice), .waiting(lateVoice)])
            // The people lookup runs outside the transcript serializer. While
            // it runs, a re-transcription lands a second waiting voice.
            let racing = MeetingDontKeepAudioContext(waitingSavedVoices: { _ in
                try? changed.write(to: meeting.transcript, atomically: true, encoding: .utf8)
                return []
            }, skippedCallKeys: [])
            assertEqual(fixture.prune(context: racing), 0)
            assertTrue(meeting.hasAudio, "the voice nobody checked is never assumed named")
        }
    }
}

// MARK: - Fixtures

private enum DontKeepSpeaker {
    case you
    case known(UUID)
    case waiting(UUID)
}

private enum DontKeepMarkdown {
    static func meeting(
        id: UUID,
        speakers: [DontKeepSpeaker] = [.you],
        rawSpeakers: String? = nil,
        extra: String = "",
        body: String = "[00:01] **You:** Synthetic words for the test.",
        date: String = "2027-01-15"
    ) -> String {
        var rows = ["speakers:"]
        for (index, speaker) in speakers.enumerated() {
            switch speaker {
            case .you:
                rows += ["  - id: \"\(index)\"", "    channel: mic", "    name: \"You\"", "    source: mic"]
            case .known(let profile):
                rows += ["  - id: \"\(index)\"", "    channel: system", "    db_id: \"\(profile.uuidString)\"",
                         "    name: \"Avery Quill\"", "    confidence: high", "    source: db"]
            case .waiting(let profile):
                rows += ["  - id: \"\(index)\"", "    channel: system", "    db_id: \"\(profile.uuidString)\"",
                         "    name: \"Speaker \(index)\"", "    confidence: unknown", "    source: db_pending"]
            }
        }
        let speakerBlock = rawSpeakers ?? rows.joined(separator: "\n")
        let extraLines = extra.isEmpty ? "" : extra + "\n"
        return "---\ncapture_type: meeting\ncapture_id: \"\(id.uuidString)\"\ndate: \"\(date)\"\ntime: \"12:00:00\"\n\(extraLines)\(speakerBlock)\n---\n\n# Synthetic\n\n## Transcript\n\n\(body)\n"
    }

    static func readiness(
        _ markdown: String,
        id: UUID,
        checked: Set<UUID> = [],
        unnamed: Set<UUID> = [],
        skipped: Set<String> = []
    ) -> MeetingDontKeepAudioPolicy.Readiness {
        MeetingDontKeepAudioPolicy.readiness(
            markdown: markdown,
            transcriptURL: URL(fileURLWithPath: "/nonexistent/Synthetic.md"),
            expectedCaptureID: id,
            answers: .init(checked: checked, waiting: unnamed),
            skippedCallKeys: skipped
        )
    }
}

private struct DontKeepMeeting {
    let transcript: URL
    let audioDirectory: URL
    let audio: [URL]
    let captureID: UUID
    var hasAudio: Bool { audio.contains { FileManager.default.fileExists(atPath: $0.path) } }
}

private extension MeetingDontKeepAudioContext {
    static var allNamed: MeetingDontKeepAudioContext { .init(waitingSavedVoices: { _ in [] }, skippedCallKeys: []) }
    static var unreadable: MeetingDontKeepAudioContext { .init(waitingSavedVoices: { _ in nil }, skippedCallKeys: []) }
    static func unnamed(_ ids: Set<UUID>) -> MeetingDontKeepAudioContext {
        .init(waitingSavedVoices: { $0.intersection(ids) }, skippedCallKeys: [])
    }
}

private struct DontKeepFixture {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingDontKeep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("audio"), withIntermediateDirectories: true)
    }

    func addMeeting(
        stem: String,
        ageDays: Int = 1,
        speakers: [DontKeepSpeaker] = [.you],
        audio names: [String] = ["microphone.m4a", "system_audio.m4a"],
        extra: String = ""
    ) throws -> DontKeepMeeting {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let day = formatter.string(from: Self.now.addingTimeInterval(-Double(ageDays) * 86_400))
        let id = UUID()
        let transcript = root.appendingPathComponent("\(stem).md")
        try DontKeepMarkdown.meeting(id: id, speakers: speakers, extra: extra, date: day)
            .write(to: transcript, atomically: true, encoding: .utf8)
        let directory = root.appendingPathComponent("audio/\(stem)_audio", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let urls = names.map { directory.appendingPathComponent($0) }
        for url in urls { try Data("synthetic fixture bytes".utf8).write(to: url) }
        return DontKeepMeeting(transcript: transcript, audioDirectory: directory, audio: urls, captureID: id)
    }

    func prune(
        context: MeetingDontKeepAudioContext?,
        window: AudioRetentionWindow = .dontKeep
    ) -> Int {
        MeetingAudioStorageManager.pruneRetainedAudio(
            in: root,
            now: Self.now,
            retentionWindowProvider: { window },
            dontKeep: context
        )
    }

    func close() {
        guard root.lastPathComponent.hasPrefix("MeetingDontKeep-"),
              root.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL else {
            preconditionFailure("refusing unowned fixture cleanup")
        }
        try? FileManager.default.removeItem(at: root)
    }
}

private func withDontKeepFixture(_ body: (DontKeepFixture) throws -> Void) {
    do {
        let fixture = try DontKeepFixture()
        defer { fixture.close() }
        try body(fixture)
    } catch {
        assertTrue(false, "owned fixture failed: \(error)")
    }
}

/// A one-shot flag a test thread can wait on.
private final class DontKeepSignal: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    func fire() { semaphore.signal() }
    func wait() { semaphore.wait() }
}
