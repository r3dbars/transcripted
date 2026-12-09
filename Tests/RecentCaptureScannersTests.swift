import Foundation

func testRecentCaptureScanners() async {
    runSuite("Pre-verification metadata caches require reparsing") {
        let legacy = Data("""
        {"title":"Old row","displayDate":0,"hasAudioHealth":false}
        """.utf8)
        let decoded = try? JSONDecoder().decode(CachedRecentMeetingMetadata.self, from: legacy)
        assertNil(decoded, "old cache must miss rather than hide an unchanged transcript's verification flag")
    }
    await runSuite("Saved system-audio verification survives cold and warm Home scans") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            for (name, flag) in [("Unverified", "false"), ("Verified", "true"), ("Legacy", "")] {
                try? writeRecentLoaderMeeting(
                    title: name, date: recentLoaderDate("2026-06-05T14:00:00Z"),
                    to: meetingsRoot.appendingPathComponent("\(name).md"),
                    extraFrontmatterLines: flag.isEmpty ? [] : ["system_audio_signal_verified: \(flag)"]
                )
            }
            let cache = RecentMeetingMetadataCache(databaseURL: nil)
            for _ in 0..<2 {
                let rows = RecentMeetingsScanner.loadRecent(limit: 10, cache: cache)
                assertEqual(rows.count, 3, "all fixtures must remain available")
                assertEqual(rows.first { $0.title == "Unverified" }?.systemAudioSignalVerified, false, "saved false survives the cache")
                assertEqual(rows.first { $0.title == "Unverified" }?.systemAudioVerificationWarning, "Didn't hear the other side", "persistent warning does not claim denial")
                assertEqual(rows.first { $0.title == "Verified" }?.systemAudioSignalVerified, true, "verified stays distinct")
                assertNil(rows.first { $0.title == "Verified" }?.systemAudioVerificationWarning, "verified recording has no warning")
                assertNil(rows.first { $0.title == "Legacy" }?.systemAudioSignalVerified, "legacy and imported absence stays unknown")
                assertNil(rows.first { $0.title == "Legacy" }?.systemAudioVerificationWarning, "absence is not false")
            }
        }
    }
    await runSuite("Meetings reads the saved call app and keeps it in its row cache") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            for (title, lines) in [("Browser Call", ["source_app: \"com.apple.Safari\""]), ("Old Meeting", [])] {
                try? writeRecentLoaderMeeting(
                    title: title, date: recentLoaderDate("2026-06-05T14:00:00Z"),
                    to: meetingsRoot.appendingPathComponent("\(title).md"),
                    extraFrontmatterLines: lines
                )
            }
            let cache = RecentMeetingMetadataCache(databaseURL: nil)
            for _ in 0..<2 {
                let rows = RecentMeetingsScanner.loadRecent(limit: 10, cache: cache)
                assertEqual(rows.count, 2, "both the new and old meeting load")
                assertEqual(rows.first { $0.title == "Browser Call" }?.sourceApp, "com.apple.Safari")
                assertNil(rows.first { $0.title == "Old Meeting" }?.sourceApp)
            }
        }
    }
    await runSuite("A starred meeting shows as starred on Home, cold and warm") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            for (name, lines) in [("Quarterly Planning", ["starred: true"]), ("Design Review", [])] {
                try? writeRecentLoaderMeeting(
                    title: name, date: recentLoaderDate("2026-06-05T14:00:00Z"),
                    to: meetingsRoot.appendingPathComponent("\(name).md"),
                    extraFrontmatterLines: lines + ["transcript_id: \(UUID().uuidString)"]
                )
            }
            let cache = RecentMeetingMetadataCache(databaseURL: nil)
            for pass in ["cold", "warm"] {
                let rows = RecentMeetingsScanner.loadRecent(limit: 10, cache: cache)
                assertEqual(rows.first { $0.title == "Quarterly Planning" }?.isStarred, true, "\(pass) scan reads the star")
                assertEqual(rows.first { $0.title == "Design Review" }?.isStarred, false, "\(pass) scan leaves unstarred rows unstarred")
                assertNotNil(rows.first { $0.title == "Quarterly Planning" }?.captureID, "\(pass) row carries stable identity")
            }
        }
    }
    await runSuite("A meeting's recorded_at offset survives cold and warm scans; older cache rows reparse") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            for (name, lines) in [("Late Call", ["recorded_at: 2026-06-05T23:30:00-07:00"]), ("Old Call", [])] {
                try? writeRecentLoaderMeeting(
                    title: name, date: recentLoaderDate("2026-06-06T06:30:00Z"),
                    to: meetingsRoot.appendingPathComponent("\(name).md"),
                    extraFrontmatterLines: lines
                )
            }
            let cache = RecentMeetingMetadataCache(databaseURL: nil)
            let lateURL = meetingsRoot.appendingPathComponent("Late Call.md")
            // A whole-second stamp survives being set again exactly.
            let modified = Date(timeIntervalSince1970: 1_780_000_000)
            try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: lateURL.path)
            for pass in ["cold", "warm"] {
                let rows = RecentMeetingsScanner.loadTodayIndex(cache: cache)?.map(\.item) ?? []
                let late = rows.first { $0.title == "Late Call" }?.recordedAt
                assertEqual(late?.utcOffsetSeconds, -25_200, "\(pass) scan keeps the saved offset")
                assertEqual(late?.instant, recentLoaderDate("2026-06-06T06:30:00Z"), "\(pass) scan keeps the instant")
                assertNil(rows.first { $0.title == "Old Call" }?.recordedAt, "\(pass) scan: no recorded_at, no offset")
                guard pass == "cold" else { continue }
                // Same size and modification date, different offset: only a
                // row served from the cache still says -07:00.
                let changed = (try? String(contentsOf: lateURL, encoding: .utf8))?
                    .replacingOccurrences(of: "23:30:00-07:00", with: "22:30:00-08:00")
                try? changed?.write(to: lateURL, atomically: false, encoding: .utf8)
                try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: lateURL.path)
                let uncached = RecentMeetingsScanner.loadTodayIndex(cache: nil)?.map(\.item) ?? []
                assertEqual(
                    uncached.first { $0.title == "Late Call" }?.recordedAt?.utcOffsetSeconds, -28_800,
                    "the uncached control reads the edited offset"
                )
            }
        }

        let item = RecentMeetingItem(
            title: "Late Call", date: Date(timeIntervalSinceReferenceDate: 0), startDate: nil, endDate: nil,
            transcriptURL: URL(fileURLWithPath: "/tmp/Late Call.md"), audio: nil, speakerStatus: .ready,
            recordedAt: CaptureRecordedAt(frontmatterValue: "2026-06-05T23:30:00-07:00")
        )
        guard let encoded = try? JSONEncoder().encode(CachedRecentMeetingMetadata(item: item)),
              var object = (try? JSONSerialization.jsonObject(with: encoded)) as? [String: Any] else {
            assertTrue(false, "payload should encode")
            return
        }
        let roundTrip = try? JSONDecoder().decode(CachedRecentMeetingMetadata.self, from: encoded)
        assertEqual(
            roundTrip?.makeItem(transcriptURL: item.transcriptURL, audio: nil).recordedAt,
            item.recordedAt,
            "a cached row keeps recorded_at"
        )
        object.removeValue(forKey: "recordedAtSchemaVersion")
        object.removeValue(forKey: "recordedAt")
        let legacy = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        assertNil(
            try? JSONDecoder().decode(CachedRecentMeetingMetadata.self, from: legacy),
            "a row cached before recorded_at was read must reparse, or travel shifts its Stats day"
        )
    }
    runSuite("The Home cache keeps star and capture identity and reparses older identity-free rows") {
        var item = RecentMeetingItem(
            title: "Quarterly Planning",
            date: Date(timeIntervalSinceReferenceDate: 0),
            startDate: nil,
            endDate: nil,
            transcriptURL: URL(fileURLWithPath: "/tmp/Quarterly Planning.md"),
            audio: nil,
            speakerStatus: .ready
        )
        item.isStarred = true
        item.captureID = UUID()
        let payload = CachedRecentMeetingMetadata(item: item)
        assertTrue(
            payload.makeItem(transcriptURL: item.transcriptURL, audio: nil).isStarred,
            "a cached starred row comes back starred"
        )

        guard let encoded = try? JSONEncoder().encode(payload),
              var object = (try? JSONSerialization.jsonObject(with: encoded)) as? [String: Any] else {
            assertTrue(false, "payload should encode")
            return
        }
        assertEqual(payload.makeItem(transcriptURL: item.transcriptURL, audio: nil).captureID, item.captureID)
        object.removeValue(forKey: "captureIdentitySchemaVersion")
        let legacy = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        let decoded = try? JSONDecoder().decode(CachedRecentMeetingMetadata.self, from: legacy)
        assertNil(decoded, "an identity-free cached row must reparse before it can authorize a mutation")
    }
    runSuite("RecentMeetingSpeakerStatus.detect flags generic speaker labels") {
        let markdown = """
        # Design review

        ## Transcript

        **00:01**  [System/Speaker 1]
        We should review this later.

        **00:12**  [Mic/Unknown speaker]
        I can follow up.
        """

        assertEqual(
            RecentMeetingSpeakerStatus.detect(in: markdown),
            .needsReview(2),
            "Generic speaker labels should surface as needing review"
        )
    }

    runSuite("RecentMeetingSpeakerStatus.detect treats named speakers as ready") {
        let markdown = """
        # Product sync

        ## Transcript

        **00:01**  [System/Maya]
        The plan looks good.

        **00:12**  [Mic/Justin]
        I will ship the follow-up.
        """

        assertEqual(
            RecentMeetingSpeakerStatus.detect(in: markdown),
            .ready,
            "Named speakers should not create a review badge"
        )
    }

    runSuite("RecentMeetingSpeakerStatus.detect ignores generic words in transcript text") {
        let markdown = """
        # Product sync

        ## Transcript

        **00:01**  [System/Maya]
        The customer said Speaker 1 and Unknown speaker during the demo.

        **00:12**  [Mic/Justin]
        I wrote Review later in the notes, but this speaker label is named.
        """

        assertEqual(
            RecentMeetingSpeakerStatus.detect(in: markdown),
            .ready,
            "Only actual speaker labels should create review work"
        )
    }

    runSuite("RecentMeetingSpeakerStatus.detect flags legacy inline generic labels") {
        let markdown = """
        # Legacy recording

        ## Full Transcript

        [00:01] [Mic/Speaker 1] Hello there.

        [00:05] [System/Review later] Nice to meet you.
        """

        assertEqual(
            RecentMeetingSpeakerStatus.detect(in: markdown),
            .needsReview(2),
            "Legacy inline transcript labels should still surface review work"
        )
    }

    runSuite("RecentMeetingSpeakerStatus.detect tolerates a malformed bold-prefixed line without crashing") {
        // Regression for a real crash: "**]" is a line that hasPrefix("**") (safe to
        // offset into), but after speakerLabel(fromTranscriptLine:) strips the "**"
        // and trims stray asterisks/whitespace, the remainder "]" is handed to
        // speakerLabel(fromBracketTimestampLine:) without ever having a leading "[".
        // firstIndex(of: "]") then lands at startIndex while
        // line.index(after: line.startIndex) steps one past it, building an inverted
        // range (`1..<0`) that trapped with "Range requires lowerBound <= upperBound"
        // before the hasPrefix("[") guard was added.
        let markdown = """
        # Malformed transcript

        ## Transcript

        **]
        A stray closing bracket right after the bold marker used to crash the scanner.

        **00:01**  [System/Maya]
        A valid speaker label on the next line should still be recognized.
        """

        assertEqual(
            RecentMeetingSpeakerStatus.detect(in: markdown),
            .ready,
            "A malformed '**]' line must not crash the scanner and must not itself be treated as a speaker label"
        )
    }

    runSuite("RecentMeetingSpeakerStatus.detect deduplicates repeated generic labels") {
        let markdown = """
        # Repeated generic labels

        ## Transcript

        **00:01** [Mic/Speaker 1]
        First line.

        **00:02** [System/Speaker 1]
        Same generic label again.

        **00:03** [System/Unknown speaker]
        Another generic label.
        """

        assertEqual(
            RecentMeetingSpeakerStatus.detect(in: markdown),
            .needsReview(2),
            "speaker review badges should count unique generic labels, not every line"
        )
        assertEqual(
            RecentMeetingSpeakerStatus.needsReview(1).summary,
            "1 speaker label needs a name",
            "singular speaker summary should read naturally"
        )
        assertEqual(
            RecentMeetingSpeakerStatus.needsReview(2).summary,
            "2 speaker labels need names",
            "plural speaker summary should explain the orange review affordance"
        )
        assertEqual(
            RecentMeetingSpeakerStatus.ready.summary,
            "Speakers ready",
            "ready speaker status should stay terse"
        )
    }

    runSuite("RecentMeetingRetranscriptionMenuActionPolicy keeps persisted-review recovery available") {
        assertFalse(
            RecentMeetingRetranscriptionMenuActionPolicy.isEnabled(
                globalUnavailableReason: "Wait for the current meeting to finish saving or transcribing before transcribing saved audio again."
            ),
            "Global meeting work should still disable the row menu re-transcribe action"
        )
        assertTrue(
            RecentMeetingRetranscriptionMenuActionPolicy.isEnabled(
                globalUnavailableReason: nil
            ),
            "Persisted review metadata should not strand retained-audio recovery after finalization fails"
        )
    }

    runSuite("RecentMeetingRetranscriptionMenuActionPolicy says why re-transcribe is greyed out") {
        assertEqual(
            RecentMeetingRetranscriptionMenuActionPolicy.title(globalUnavailableReason: nil),
            "Transcribe again",
            "an available item keeps a short plain title"
        )
        assertEqual(
            RecentMeetingRetranscriptionMenuActionPolicy.title(
                globalUnavailableReason: SavedMeetingRetranscriptionAvailabilityPolicy.unavailableReason(
                    isDictationActive: false,
                    isMeetingRecording: true,
                    isPreparingModels: false,
                    hasMeetingWork: true
                )
            ),
            "Transcribe again (after this recording)",
            "a disabled item names what it waits on, since a menu item has no tooltip"
        )
        assertEqual(
            RecentMeetingRetranscriptionMenuActionPolicy.title(globalUnavailableReason: "something new"),
            "Transcribe again (not available right now)",
            "an unmapped reason still explains itself"
        )
    }

    runSuite("HomeMeetingRowActionTargets reveal exact transcript and first retained audio") {
        let transcriptURL = URL(fileURLWithPath: "/tmp/2026-06-13 Conversación técnica Observabilidad.md")
        let audioDirectory = URL(fileURLWithPath: "/tmp/audio/2026-06-13 Conversación técnica Observabilidad_audio", isDirectory: true)
        let systemURL = audioDirectory.appendingPathComponent("system_audio.m4a")
        let micURL = audioDirectory.appendingPathComponent("microphone.m4a")
        let item = sampleRecentMeetingTitleItem(
            title: "Conversación técnica Observabilidad",
            transcriptURL: transcriptURL,
            audio: MeetingAudioAttachment(
                directoryURL: audioDirectory,
                urls: [systemURL, micURL]
            )
        )

        assertEqual(
            HomeMeetingRowActionTargets.transcriptRevealURLs(for: item),
            [transcriptURL],
            "Show transcript should select the exact markdown URL from the scanned row"
        )
        assertEqual(
            HomeMeetingRowActionTargets.audioRevealURLs(for: item),
            [systemURL],
            "Show audio should select the first retained audio URL exposed by the row attachment"
        )
        assertEqual(
            HomeMeetingRowActionTargets.audioRevealURLs(audioURLs: [micURL, systemURL]),
            [micURL],
            "failed-meeting reveal targets should preserve the presentation order"
        )
        assertEqual(
            HomeMeetingRowActionTargets.audioRevealURLs(audioURLs: []),
            [],
            "missing retained audio should not fabricate a Finder target"
        )
    }

    runSuite("SavedMeetingRetranscriptionAvailabilityPolicy blocks while models prepare") {
        assertEqual(
            SavedMeetingRetranscriptionAvailabilityPolicy.unavailableReason(
                isDictationActive: false,
                isMeetingRecording: false,
                isPreparingModels: true,
                hasMeetingWork: false
            ),
            "Preparing models…",
            "saved-meeting re-transcription should not accept duplicate clicks while model prep is in flight"
        )
    }

    runSuite("SavedMeetingRetranscriptionAvailabilityPolicy blocks during live work") {
        assertEqual(
            SavedMeetingRetranscriptionAvailabilityPolicy.unavailableReason(
                isDictationActive: true,
                isMeetingRecording: false,
                isPreparingModels: false,
                hasMeetingWork: false
            ),
            "Wait for the current dictation to finish before transcribing saved audio again.",
            "saved-meeting re-transcription should not race an active dictation"
        )
        assertEqual(
            SavedMeetingRetranscriptionAvailabilityPolicy.unavailableReason(
                isDictationActive: false,
                isMeetingRecording: true,
                isPreparingModels: false,
                hasMeetingWork: false
            ),
            "Stop the current recording before transcribing saved audio again.",
            "saved-meeting re-transcription should not start while a meeting is recording"
        )
        assertEqual(
            SavedMeetingRetranscriptionAvailabilityPolicy.unavailableReason(
                isDictationActive: false,
                isMeetingRecording: false,
                isPreparingModels: false,
                hasMeetingWork: true
            ),
            "Wait for the current meeting to finish saving or transcribing before transcribing saved audio again.",
            "saved-meeting re-transcription should stay single-flight with background meeting work"
        )
        assertNil(
            SavedMeetingRetranscriptionAvailabilityPolicy.unavailableReason(
                isDictationActive: false,
                isMeetingRecording: false,
                isPreparingModels: false,
                hasMeetingWork: false
            ),
            "pending speaker review must not strand retained-audio re-transcription recovery"
        )
    }

    runSuite("SavedMeetingRetranscriptionAvailabilityPolicy allows idle saved meetings") {
        assertNil(
            SavedMeetingRetranscriptionAvailabilityPolicy.unavailableReason(
                isDictationActive: false,
                isMeetingRecording: false,
                isPreparingModels: false,
                hasMeetingWork: false
            ),
            "idle saved meetings with retained audio should stay re-transcribable"
        )
    }

    await runSuite("RecentCaptureLoader keeps Home dashboard loading bounded with a large local history") {
        let fm = FileManager.default
        let root = temporaryRecentCapturePerformanceRoot(fileManager: fm)
        let meetingDir = root.appendingPathComponent("meetings", isDirectory: true)
        let dictationDir = root.appendingPathComponent("dictations", isDirectory: true)
        let today = recentCapturePerformanceDate(year: 2026, month: 5, day: 31)
        defer { try? fm.removeItem(at: root) }

        do {
            try fm.createDirectory(at: meetingDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: dictationDir, withIntermediateDirectories: true)
            try writeRecentCapturePerformanceMeetings(
                count: 500,
                namedSpeakersPerMeeting: 64,
                directory: meetingDir,
                fileManager: fm,
                today: today
            )
            try writeRecentCapturePerformanceDictations(
                dayCount: 120,
                entriesPerDay: 3,
                directory: dictationDir,
                today: today
            )
        } catch {
            assertTrue(false, "performance fixture setup should succeed: \(error)")
            return
        }

        // Speed is CI's job (scripts/ops/performance-budget.rb
        // --check-home-recent-captures, whose benchmark uses this same
        // 64-named-speaker meeting shape), not this test's: a wall-clock limit
        // fails on a busy machine. This checks what the load returns.
        let snapshot = await RecentCaptureLoader.load(
            dictationLimit: 5,
            meetingLimit: 5,
            includeDictationCounts: true,
            meetingDirectory: meetingDir,
            dictationDirectory: dictationDir,
            today: today
        )

        assertEqual(snapshot.meetings.count, 5, "Home should only prepare the visible recent meetings")
        assertEqual(snapshot.dictations.count, 5, "Home should only prepare the visible recent dictations")
        assertEqual(snapshot.dictationCounts.total, 360, "Home stats should still count the whole dictation history")
        assertEqual(snapshot.dictationCounts.today, 3, "Home stats should count today's dictations")
        assertEqual(snapshot.dictationCounts.totalWords, 2_160, "Home stats should sum dictated words")
        assertTrue(
            snapshot.meetings.allSatisfy { $0.speakerStatus == .ready },
            "Home should not treat large sets of real named speakers as review work"
        )
    }

    await testRecentCaptureLoader()
}

private func temporaryRecentCapturePerformanceRoot(fileManager: FileManager) -> URL {
    fileManager.temporaryDirectory.appendingPathComponent(
        "TranscriptedRecentCapturePerformance-\(UUID().uuidString)",
        isDirectory: true
    )
}

private func writeRecentCapturePerformanceMeetings(
    count: Int,
    namedSpeakersPerMeeting: Int,
    directory: URL,
    fileManager: FileManager,
    today: Date
) throws {
    for index in 0..<count {
        let recordedAt = today.addingTimeInterval(TimeInterval(-index * 60))
        let title = String(format: "Performance Meeting %03d", index)
        let transcriptLines = (0..<namedSpeakersPerMeeting)
            .map { speakerIndex in
                let timestamp = String(format: "00:%02d", speakerIndex % 60)
                let channel = speakerIndex.isMultiple(of: 2) ? "System" : "Mic"
                return """
                **\(timestamp)**  [\(channel)/Person \(index)-\(speakerIndex)]
                Checking Home performance with a real named speaker.
                """
            }
            .joined(separator: "\n\n")
        let transcript = """
        ---
        capture_type: meeting
        title: "\(title)"
        date: 2026-05-31
        time: 10:00:00
        duration: "12:30"
        mic_utterances: 1
        system_utterances: \(namedSpeakersPerMeeting)
        total_word_count: \(namedSpeakersPerMeeting * 8)
        ---

        ## Transcript

        \(transcriptLines)
        """
        let url = directory.appendingPathComponent(String(format: "Meeting_%03d.md", index))
        try transcript.write(to: url, atomically: true, encoding: .utf8)
        try fileManager.setAttributes(
            [
                .creationDate: recordedAt,
                .modificationDate: recordedAt
            ],
            ofItemAtPath: url.path
        )
    }
}

private func writeRecentCapturePerformanceDictations(
    dayCount: Int,
    entriesPerDay: Int,
    directory: URL,
    today: Date
) throws {
    let calendar = recentCapturePerformanceCalendar()
    let dayFormatter = recentCaptureDayFormatter()
    let isoFormatter = ISO8601DateFormatter()
    isoFormatter.formatOptions = [.withInternetDateTime]

    for dayOffset in 0..<dayCount {
        guard let day = calendar.date(byAdding: .day, value: -dayOffset, to: today) else {
            continue
        }

        let dayString = dayFormatter.string(from: day)
        var sections: [String] = [
            """
            ---
            title: "Dictations for \(dayString)"
            date: \(dayString)
            capture_type: dictation_day
            ---

            # Dictations for \(dayString)
            """
        ]

        for entryIndex in 0..<entriesPerDay {
            let capturedAt = day.addingTimeInterval(TimeInterval(entryIndex * 600))
            sections.append(
                """
                ## 10:0\(entryIndex) AM - Performance entry \(entryIndex)

                Entry ID: `dictation-\(dayOffset)-\(entryIndex)`
                Captured: \(isoFormatter.string(from: capturedAt))
                Source app: Notes
                Delivery: pasted
                Words: 6
                Characters: 42

                one two three four five six
                """
            )
        }

        let url = directory.appendingPathComponent("Dictations_\(dayString).md")
        try sections.joined(separator: "\n\n").write(to: url, atomically: true, encoding: .utf8)
    }
}

private func recentCapturePerformanceDate(year: Int, month: Int, day: Int) -> Date {
    let calendar = recentCapturePerformanceCalendar()
    return DateComponents(calendar: calendar, timeZone: calendar.timeZone, year: year, month: month, day: day, hour: 12)
        .date ?? Date(timeIntervalSince1970: 0)
}

private func recentCapturePerformanceCalendar() -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    return calendar
}

private func recentCaptureDayFormatter() -> DateFormatter {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter
}

func testRecentCaptureLoader() async {
    await runSuite("RecentCaptureLoader returns newest rows and requested dictation counts from a temp library") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            let dictationsRoot = captureRoot.appendingPathComponent("dictations", isDirectory: true)

            try? writeRecentLoaderMeeting(
                title: "Older Sync",
                date: recentLoaderDate("2026-05-17T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("older.md", isDirectory: false)
            )
            try? writeRecentLoaderMeeting(
                title: "Newer Sync",
                date: recentLoaderDate("2026-05-18T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("newer.md", isDirectory: false)
            )
            _ = try? DictationTranscriptStore.save(
                text: "older dictation words",
                sourceApp: nil,
                delivery: .copied,
                createdAt: recentLoaderDate("2026-05-17T13:00:00Z"),
                directory: dictationsRoot
            )
            _ = try? DictationTranscriptStore.save(
                text: "newer dictation words now",
                sourceApp: nil,
                delivery: .pasted,
                createdAt: recentLoaderDate("2026-05-18T13:00:00Z"),
                directory: dictationsRoot
            )

            let snapshot = await RecentCaptureLoader.load(
                dictationLimit: 2,
                meetingLimit: 2,
                includeDictationCounts: true
            )

            assertEqual(snapshot.meetings.map(\.title), ["Newer Sync", "Older Sync"], "meetings should be newest-first")
            assertEqual(snapshot.dictations.map(\.text), ["newer dictation words now", "older dictation words"], "dictations should be newest-first")
            assertEqual(snapshot.dictationCounts.total, 2, "requested dictation counts should include all entries")
            assertEqual(snapshot.dictationCounts.totalWords, 7, "requested dictation counts should include word totals")
        }
    }

    await runSuite("RecentCaptureLoader cancellation returns no stale rows") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            let dictationsRoot = captureRoot.appendingPathComponent("dictations", isDirectory: true)
            for index in 0..<200 {
                let date = Date(timeIntervalSince1970: 1_779_470_400 - Double(index * 60))
                try? writeRecentLoaderMeeting(
                    title: "Canceled Sync \(index)",
                    date: date,
                    to: meetingsRoot.appendingPathComponent("meeting-\(index).md", isDirectory: false)
                )
                _ = try? DictationTranscriptStore.save(
                    text: "canceled dictation \(index)",
                    sourceApp: nil,
                    delivery: .copied,
                    createdAt: date,
                    directory: dictationsRoot
                )
            }

            let task = Task {
                await RecentCaptureLoader.load(
                    dictationLimit: 10,
                    meetingLimit: 10,
                    includeDictationCounts: true
                )
            }
            task.cancel()
            let snapshot = await task.value

            assertEqual(snapshot.meetings.count, 0, "canceled loads should not publish meeting rows")
            assertEqual(snapshot.dictations.count, 0, "canceled loads should not publish dictation rows")
            assertEqual(snapshot.dictationCounts.total, 0, "canceled loads should not publish stale counts")
        }
    }

    await runSuite("RecentCaptureLoader active tasks still publish rows") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            let dictationsRoot = captureRoot.appendingPathComponent("dictations", isDirectory: true)

            try? writeRecentLoaderMeeting(
                title: "Active Task Row",
                date: recentLoaderDate("2026-06-04T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("active.md", isDirectory: false)
            )
            _ = try? DictationTranscriptStore.save(
                text: "active task dictation row",
                sourceApp: nil,
                delivery: .copied,
                createdAt: recentLoaderDate("2026-06-04T13:00:00Z"),
                directory: dictationsRoot
            )

            let task = Task {
                await RecentCaptureLoader.load(
                    dictationLimit: 1,
                    meetingLimit: 1,
                    includeDictationCounts: true
                )
            }
            let snapshot = await task.value

            assertEqual(snapshot.meetings.map(\.title), ["Active Task Row"], "active task loads should still publish meeting rows")
            assertEqual(snapshot.dictations.map(\.text), ["active task dictation row"], "active task loads should still publish dictation rows")
            assertEqual(snapshot.dictationCounts.total, 1, "active task loads should still publish requested counts")
        }
    }

    await runSuite("RecentMeetingsScanner cancellation returns no rows") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)

            try? writeRecentLoaderMeeting(
                title: "Canceled Scanner Row A",
                date: recentLoaderDate("2026-06-05T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("canceled-a.md", isDirectory: false)
            )
            try? writeRecentLoaderMeeting(
                title: "Canceled Scanner Row B",
                date: recentLoaderDate("2026-06-04T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("canceled-b.md", isDirectory: false)
            )

            let task = Task { () -> [RecentMeetingItem] in
                while !Task.isCancelled {
                    await Task.yield()
                }
                return RecentMeetingsScanner.loadRecent(limit: 2)
            }
            task.cancel()
            let meetings = await task.value

            assertEqual(meetings.count, 0, "canceled scanner tasks should fail closed before publishing meeting rows")
        }
    }

    await runSuite("RecentMeetingsScanner reads issue 500 audio-health frontmatter") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)

            try? writeRecentLoaderMeeting(
                title: "Muffled Mic Sync",
                date: recentLoaderDate("2026-06-05T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("muffled.md", isDirectory: false),
                extraFrontmatterLines: [
                    "audio_health: mic_attenuated_by_call_app",
                    "mic_boost_prompt: shown",
                ]
            )
            try? writeRecentLoaderMeeting(
                title: "Healthy Sync",
                date: recentLoaderDate("2026-06-04T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("healthy.md", isDirectory: false)
            )

            let meetings = RecentMeetingsScanner.loadRecent(limit: 2)

            assertEqual(meetings.count, 2, "both fixtures should load")
            assertEqual(
                meetings.first?.audioHealth,
                RecentMeetingAudioHealth(micBoostPromptOutcome: "shown"),
                "audio_health frontmatter should surface the prompt outcome on the row item"
            )
            assertNil(
                meetings.last?.audioHealth,
                "meetings without the audio_health key should not carry an audio-health hint"
            )
        }
    }

    await runSuite("RecentMeetingsScanner serves a warm metadata index without re-reading transcripts") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            let meetingURL = meetingsRoot.appendingPathComponent("indexed.md", isDirectory: false)

            // Generic speaker labels + an audio-health key so non-trivial derived
            // fields (needs-review count, audio health) must round-trip through the
            // index, not just the title.
            try? writeRecentLoaderMeeting(
                title: "Indexed Sync",
                date: recentLoaderDate("2026-06-06T14:00:00Z"),
                to: meetingURL,
                micLabel: "Speaker 1",
                systemLabel: "Speaker 2",
                extraFrontmatterLines: [
                    "audio_health: mic_attenuated_by_call_app",
                    "mic_boost_prompt: shown",
                ]
            )

            let cache = RecentMeetingMetadataCache(databaseURL: nil)

            // Cold load parses the file and populates the index.
            let cold = RecentMeetingsScanner.loadRecent(limit: 1, cache: cache)
            assertEqual(cold.count, 1, "cold load should return the meeting row")
            let coldItem = cold.first
            assertEqual(coldItem?.title, "Indexed Sync", "cold load should read the title from the file")
            assertEqual(
                coldItem?.speakerStatus,
                .needsReview(2),
                "cold load should flag the two generic speaker labels"
            )
            assertEqual(
                coldItem?.audioHealth,
                RecentMeetingAudioHealth(micBoostPromptOutcome: "shown"),
                "cold load should surface the audio-health hint"
            )

            // Make the transcript content unreadable. Any code path that opens the
            // file for reading would now fail and drop the row; `stat` metadata
            // (mtime/size) the index validity check relies on is unaffected.
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o000],
                ofItemAtPath: meetingURL.path
            )
            defer {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o644],
                    ofItemAtPath: meetingURL.path
                )
            }

            // Control: with a fresh empty index the unreadable file produces no row,
            // proving the warm hit below genuinely avoided reading the file.
            let control = RecentMeetingsScanner.loadRecent(
                limit: 1,
                cache: RecentMeetingMetadataCache(databaseURL: nil)
            )
            assertEqual(
                control.count,
                0,
                "an unreadable transcript should yield no row when the index is cold"
            )

            // Warm load serves the row straight from the index — no transcript read.
            let warm = RecentMeetingsScanner.loadRecent(limit: 1, cache: cache)
            assertEqual(warm.count, 1, "warm load should still return the row from the index")
            let warmItem = warm.first
            assertEqual(warmItem?.title, coldItem?.title, "warm title should match the indexed value")
            assertEqual(warmItem?.date, coldItem?.date, "warm display date should match the indexed value")
            assertEqual(warmItem?.startDate, coldItem?.startDate, "warm start date should match the indexed value")
            assertEqual(warmItem?.endDate, coldItem?.endDate, "warm end date should match the indexed value")
            assertEqual(
                warmItem?.speakerStatus,
                coldItem?.speakerStatus,
                "warm speaker status should match the indexed value"
            )
            assertEqual(
                warmItem?.audioHealth,
                coldItem?.audioHealth,
                "warm audio health should match the indexed value"
            )
        }
    }

    await runSuite("RecentMeetingsScanner re-parses when the transcript changes under a warm index") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            let meetingURL = meetingsRoot.appendingPathComponent("mutating.md", isDirectory: false)

            try? writeRecentLoaderMeeting(
                title: "Before Edit",
                date: recentLoaderDate("2026-06-06T14:00:00Z"),
                to: meetingURL
            )

            let cache = RecentMeetingMetadataCache(databaseURL: nil)
            let first = RecentMeetingsScanner.loadRecent(limit: 1, cache: cache)
            assertEqual(first.first?.title, "Before Edit", "first load should read the original title")

            // Rewrite with a new title and a fresh modification stamp; the stamp
            // change must invalidate the cached row so the new title is reflected.
            try? writeRecentLoaderMeeting(
                title: "After Edit",
                date: recentLoaderDate("2026-06-06T14:00:00Z"),
                to: meetingURL,
                fileDate: recentLoaderDate("2026-06-07T09:00:00Z")
            )

            let second = RecentMeetingsScanner.loadRecent(limit: 1, cache: cache)
            assertEqual(
                second.first?.title,
                "After Edit",
                "a changed transcript should invalidate the index and re-parse"
            )
        }
    }

    runSuite("RecentMeetingMicBoostHintPolicy offers the enable action only while it can still help") {
        let unprompted = RecentMeetingAudioHealth(micBoostPromptOutcome: nil)
        let shown = RecentMeetingAudioHealth(micBoostPromptOutcome: "shown")
        let declined = RecentMeetingAudioHealth(micBoostPromptOutcome: "declined")
        let accepted = RecentMeetingAudioHealth(micBoostPromptOutcome: "accepted")
        let meetingDate = recentLoaderDate("2026-06-05T13:00:00Z")

        func offers(
            _ health: RecentMeetingAudioHealth?,
            preferenceEnabled: Bool = false,
            hiddenThrough: Date? = nil
        ) -> Bool {
            RecentMeetingMicBoostHintPolicy.shouldOfferEnableAction(
                audioHealth: health,
                meetingDate: meetingDate,
                voiceProcessingPreferenceEnabled: preferenceEnabled,
                hintsHiddenThrough: hiddenThrough
            )
        }

        assertFalse(offers(nil), "healthy meetings should never offer the enable action")
        assertFalse(offers(accepted), "an accepted in-meeting boost already boosted that meeting; no hint needed")
        assertFalse(
            offers(shown, preferenceEnabled: true),
            "users who chose Apple voice processing in Settings should stop seeing hints on old rows"
        )
        assertTrue(
            offers(declined),
            "a declined prompt with the preference still off should keep the post-meeting backstop"
        )
        assertTrue(offers(shown), "a shown-but-unanswered prompt should keep the post-meeting backstop")
        assertTrue(offers(unprompted), "attenuated meetings without a recorded outcome should still offer the action")
        assertFalse(
            offers(declined, hiddenThrough: meetingDate),
            "a meeting saved before the user asked for a one-meeting boost stays quiet"
        )
        assertFalse(
            offers(declined, hiddenThrough: meetingDate.addingTimeInterval(3600)),
            "the 1.1.63 move off a saved boost hides hints on every older row"
        )
        assertTrue(
            offers(declined, hiddenThrough: meetingDate.addingTimeInterval(-60)),
            "a muffled meeting after the boosted one hints again, since the boost lasted one meeting"
        )
    }

    await runSuite("DictationTranscriptStore cancellation skips recent dictation rows") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let dictationsRoot = captureRoot.appendingPathComponent("dictations", isDirectory: true)

            _ = try? DictationTranscriptStore.save(
                text: "canceled recent dictation row",
                sourceApp: nil,
                delivery: .copied,
                createdAt: recentLoaderDate("2026-06-05T13:00:00Z"),
                directory: dictationsRoot
            )

            let task = Task { () -> [SavedDictationEntry] in
                while !Task.isCancelled {
                    await Task.yield()
                }
                return DictationTranscriptStore.recentSavedDictations(limit: 1, directory: dictationsRoot)
            }
            task.cancel()
            let dictations = await task.value

            assertEqual(dictations.count, 0, "canceled dictation row scans should fail closed before publishing entries")
        }
    }

    await runSuite("DictationTranscriptStore cancellation skips dictation counts") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let dictationsRoot = captureRoot.appendingPathComponent("dictations", isDirectory: true)
            let today = recentLoaderDate("2026-06-05T13:00:00Z")

            _ = try? DictationTranscriptStore.save(
                text: "canceled count dictation row",
                sourceApp: nil,
                delivery: .copied,
                createdAt: today,
                directory: dictationsRoot
            )

            let task = Task { () -> DictationTranscriptCounts in
                while !Task.isCancelled {
                    await Task.yield()
                }
                return DictationTranscriptStore.savedDictationCounts(directory: dictationsRoot, today: today)
            }
            task.cancel()
            let counts = await task.value

            assertEqual(counts.total, 0, "canceled count scans should not publish total entries")
            assertEqual(counts.today, 0, "canceled count scans should not publish today's entries")
            assertEqual(counts.totalWords, 0, "canceled count scans should not publish word totals")
        }
    }

    await runSuite("DictationTranscriptStore cancelled count scan keeps the stats cache") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let dictationsRoot = captureRoot.appendingPathComponent("dictations", isDirectory: true)
            let today = recentLoaderDate("2026-06-05T13:00:00Z")
            for dayOffset in 0..<3 {
                _ = try? DictationTranscriptStore.save(
                    text: "cached count row \(dayOffset)",
                    sourceApp: nil,
                    delivery: .copied,
                    createdAt: today.addingTimeInterval(-Double(dayOffset) * 86_400),
                    directory: dictationsRoot
                )
            }

            DictationTranscriptStore.resetSavedDictationCountsCacheForTesting()
            defer { DictationTranscriptStore.resetSavedDictationCountsCacheForTesting() }
            let warm = DictationTranscriptStore.savedDictationCounts(directory: dictationsRoot, today: today)
            let warmMisses = DictationTranscriptStore.savedDictationCountsCacheMissesForTesting()

            let task = Task { () -> DictationTranscriptCounts in
                while !Task.isCancelled {
                    await Task.yield()
                }
                return DictationTranscriptStore.savedDictationCounts(directory: dictationsRoot, today: today)
            }
            task.cancel()
            _ = await task.value

            let after = DictationTranscriptStore.savedDictationCounts(directory: dictationsRoot, today: today)
            let afterMisses = DictationTranscriptStore.savedDictationCountsCacheMissesForTesting()

            assertEqual(warm.total, 3, "warm scan should count every saved dictation")
            assertEqual(warmMisses, 3, "warm scan should parse each day file once")
            assertEqual(after.total, 3, "scan after a cancelled one should still count everything")
            assertEqual(afterMisses, warmMisses, "a cancelled scan must not prune cached stats for files it never reached")
        }
    }

    await runSuite("RecentCaptureLoader honors different positive limits per surface") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            let dictationsRoot = captureRoot.appendingPathComponent("dictations", isDirectory: true)

            for index in 0..<3 {
                let date = Date(timeIntervalSince1970: 1_779_470_400 + Double(index * 60))
                try? writeRecentLoaderMeeting(
                    title: "Split Limit Capture \(index)",
                    date: date,
                    to: meetingsRoot.appendingPathComponent("split-\(index).md", isDirectory: false)
                )
                _ = try? DictationTranscriptStore.save(
                    text: "split limit dictation \(index)",
                    sourceApp: nil,
                    delivery: .copied,
                    createdAt: date,
                    directory: dictationsRoot
                )
            }

            let snapshot = await RecentCaptureLoader.load(
                dictationLimit: 1,
                meetingLimit: 2,
                includeDictationCounts: true
            )

            assertEqual(snapshot.meetings.map(\.title), ["Split Limit Capture 2", "Split Limit Capture 1"], "meeting rows should honor their own page size")
            assertEqual(snapshot.dictations.map(\.text), ["split limit dictation 2"], "dictation rows should honor their own page size")
            assertEqual(snapshot.dictationCounts.total, 3, "requested counts should stay independent of the row page size")
        }
    }

    await runSuite("RecentCaptureLoader treats negative dictation limits as row-disabled") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            let dictationsRoot = captureRoot.appendingPathComponent("dictations", isDirectory: true)

            try? writeRecentLoaderMeeting(
                title: "Meeting With Negative Dictation Limit",
                date: recentLoaderDate("2026-05-28T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("meeting.md", isDirectory: false)
            )
            _ = try? DictationTranscriptStore.save(
                text: "counted dictation row",
                sourceApp: nil,
                delivery: .copied,
                createdAt: recentLoaderDate("2026-05-28T13:00:00Z"),
                directory: dictationsRoot
            )

            let snapshot = await RecentCaptureLoader.load(
                dictationLimit: -1,
                meetingLimit: 1,
                includeDictationCounts: true
            )

            assertEqual(snapshot.meetings.map(\.title), ["Meeting With Negative Dictation Limit"], "negative dictation limits should not block meeting rows")
            assertEqual(snapshot.dictations.count, 0, "negative dictation limits should disable dictation rows")
            assertEqual(snapshot.dictationCounts.total, 1, "requested counts should still load when dictation rows are disabled")
        }
    }

    await runSuite("RecentCaptureLoader treats negative meeting limits as row-disabled") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            let dictationsRoot = captureRoot.appendingPathComponent("dictations", isDirectory: true)

            try? writeRecentLoaderMeeting(
                title: "Hidden Negative Meeting Limit",
                date: recentLoaderDate("2026-05-29T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("meeting.md", isDirectory: false)
            )
            _ = try? DictationTranscriptStore.save(
                text: "visible negative meeting limit dictation",
                sourceApp: nil,
                delivery: .copied,
                createdAt: recentLoaderDate("2026-05-29T13:00:00Z"),
                directory: dictationsRoot
            )

            let snapshot = await RecentCaptureLoader.load(
                dictationLimit: 1,
                meetingLimit: -1,
                includeDictationCounts: true
            )

            assertEqual(snapshot.meetings.count, 0, "negative meeting limits should disable meeting rows")
            assertEqual(snapshot.dictations.map(\.text), ["visible negative meeting limit dictation"], "negative meeting limits should not block dictation rows")
            assertEqual(snapshot.dictationCounts.total, 1, "requested counts should still load when meeting rows are disabled")
        }
    }

    await runSuite("RecentCaptureLoader handles split zero limits without counts") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            let dictationsRoot = captureRoot.appendingPathComponent("dictations", isDirectory: true)

            try? writeRecentLoaderMeeting(
                title: "Only Meeting Row",
                date: recentLoaderDate("2026-05-19T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("meeting.md", isDirectory: false)
            )
            _ = try? DictationTranscriptStore.save(
                text: "hidden dictation row",
                sourceApp: nil,
                delivery: .copied,
                createdAt: recentLoaderDate("2026-05-19T13:00:00Z"),
                directory: dictationsRoot
            )

            let snapshot = await RecentCaptureLoader.load(
                dictationLimit: 0,
                meetingLimit: 1,
                includeDictationCounts: false
            )

            assertEqual(snapshot.meetings.map(\.title), ["Only Meeting Row"], "meeting rows should still load when dictation rows are disabled")
            assertEqual(snapshot.dictations.count, 0, "zero dictation limit should not return saved dictations")
            assertEqual(snapshot.dictationCounts.total, 0, "disabled counts should stay empty even when dictations exist")
        }
    }

    await runSuite("RecentCaptureLoader handles zero meeting limits without dropping dictations") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            let dictationsRoot = captureRoot.appendingPathComponent("dictations", isDirectory: true)

            try? writeRecentLoaderMeeting(
                title: "Synthetic Capture Row",
                date: recentLoaderDate("2026-05-20T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("meeting.md", isDirectory: false)
            )
            _ = try? DictationTranscriptStore.save(
                text: "visible dictation row",
                sourceApp: nil,
                delivery: .copied,
                createdAt: recentLoaderDate("2026-05-20T13:00:00Z"),
                directory: dictationsRoot
            )

            let snapshot = await RecentCaptureLoader.load(
                dictationLimit: 1,
                meetingLimit: 0,
                includeDictationCounts: false
            )

            assertEqual(snapshot.meetings.count, 0, "zero meeting limit should not return meeting rows")
            assertEqual(snapshot.dictations.map(\.text), ["visible dictation row"], "dictation rows should still load when meeting rows are disabled")
            assertEqual(snapshot.dictationCounts.total, 0, "disabled counts should stay empty for split zero-limit loads")
        }
    }

    await runSuite("RecentCaptureLoader supports requested count-only loads") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            let dictationsRoot = captureRoot.appendingPathComponent("dictations", isDirectory: true)

            try? writeRecentLoaderMeeting(
                title: "Synthetic Count Row",
                date: recentLoaderDate("2026-05-21T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("meeting.md", isDirectory: false)
            )
            _ = try? DictationTranscriptStore.save(
                text: "first count row",
                sourceApp: nil,
                delivery: .copied,
                createdAt: recentLoaderDate("2026-05-20T13:00:00Z"),
                directory: dictationsRoot
            )
            _ = try? DictationTranscriptStore.save(
                text: "second count row",
                sourceApp: nil,
                delivery: .pasted,
                createdAt: recentLoaderDate("2026-05-21T13:00:00Z"),
                directory: dictationsRoot
            )

            let snapshot = await RecentCaptureLoader.load(
                dictationLimit: 0,
                meetingLimit: 0,
                includeDictationCounts: true
            )

            assertEqual(snapshot.meetings.count, 0, "count-only loads should not return meeting rows")
            assertEqual(snapshot.dictations.count, 0, "count-only loads should not return dictation rows")
            assertEqual(snapshot.dictationCounts.total, 2, "requested count-only loads should still compute total dictations")
            assertEqual(snapshot.dictationCounts.totalWords, 6, "requested count-only loads should still compute word totals")
        }
    }

    await runSuite("RecentCaptureLoader returns newest same-day dictations when meetings are disabled") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let dictationsRoot = captureRoot.appendingPathComponent("dictations", isDirectory: true)

            _ = try? DictationTranscriptStore.save(
                text: "same day older row",
                sourceApp: nil,
                delivery: .copied,
                createdAt: recentLoaderDate("2026-06-01T13:00:00Z"),
                directory: dictationsRoot
            )
            _ = try? DictationTranscriptStore.save(
                text: "same day newer row",
                sourceApp: nil,
                delivery: .pasted,
                createdAt: recentLoaderDate("2026-06-01T14:00:00Z"),
                directory: dictationsRoot
            )

            let snapshot = await RecentCaptureLoader.load(
                dictationLimit: 2,
                meetingLimit: 0,
                includeDictationCounts: false
            )

            assertEqual(snapshot.meetings.count, 0, "disabled meeting rows should stay empty")
            assertEqual(snapshot.dictations.map(\.text), ["same day newer row", "same day older row"], "same-day dictations should stay newest-first")
            assertEqual(snapshot.dictationCounts.total, 0, "disabled counts should stay empty")
        }
    }

    await runSuite("RecentCaptureLoader fills dictation limit after skipping non-dictation markdown") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let dictationsRoot = captureRoot.appendingPathComponent("dictations", isDirectory: true)
            let unrelatedMarkdown = dictationsRoot.appendingPathComponent("notes.md", isDirectory: false)

            try? """
            # Not a dictation day

            ## 9:00 AM - Looks similar

            Words: 100

            This is not a saved dictation artifact.
            """.write(to: unrelatedMarkdown, atomically: true, encoding: .utf8)
            _ = try? DictationTranscriptStore.save(
                text: "newer valid dictation row",
                sourceApp: nil,
                delivery: .copied,
                createdAt: recentLoaderDate("2026-05-31T14:00:00Z"),
                directory: dictationsRoot
            )
            _ = try? DictationTranscriptStore.save(
                text: "older valid dictation row",
                sourceApp: nil,
                delivery: .pasted,
                createdAt: recentLoaderDate("2026-05-30T14:00:00Z"),
                directory: dictationsRoot
            )

            let snapshot = await RecentCaptureLoader.load(
                dictationLimit: 2,
                meetingLimit: 0,
                includeDictationCounts: true
            )

            assertEqual(snapshot.dictations.map(\.text), ["newer valid dictation row", "older valid dictation row"], "non-dictation markdown should not consume dictation slots")
            assertEqual(snapshot.dictationCounts.total, 2, "non-dictation markdown should not inflate dictation counts")
            assertEqual(snapshot.dictationCounts.totalWords, 8, "counts should only include real dictation rows")
        }
    }

    await runSuite("RecentCaptureLoader fills dictation limit after an empty newer day file") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let dictationsRoot = captureRoot.appendingPathComponent("dictations", isDirectory: true)
            let emptyDayFile = dictationsRoot.appendingPathComponent("Dictations_2026-06-02.md", isDirectory: false)

            try? """
            ---
            title: "Dictations for June 2, 2026"
            date: 2026-06-02
            capture_type: dictation_day
            ---

            # Dictations for June 2, 2026
            """.write(to: emptyDayFile, atomically: true, encoding: .utf8)
            _ = try? DictationTranscriptStore.save(
                text: "filled newer dictation row",
                sourceApp: nil,
                delivery: .copied,
                createdAt: recentLoaderDate("2026-06-01T14:00:00Z"),
                directory: dictationsRoot
            )
            _ = try? DictationTranscriptStore.save(
                text: "filled older dictation row",
                sourceApp: nil,
                delivery: .pasted,
                createdAt: recentLoaderDate("2026-05-31T14:00:00Z"),
                directory: dictationsRoot
            )

            let snapshot = await RecentCaptureLoader.load(
                dictationLimit: 2,
                meetingLimit: 0,
                includeDictationCounts: true
            )

            assertEqual(snapshot.dictations.map(\.text), ["filled newer dictation row", "filled older dictation row"], "empty newer day files should not starve older valid dictations")
            assertEqual(snapshot.dictationCounts.total, 2, "empty dictation day files should count as zero entries")
        }
    }

    await runSuite("RecentCaptureLoader fills dictation limit after skipping unreadable newer day files") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let dictationsRoot = captureRoot.appendingPathComponent("dictations", isDirectory: true)
            let unreadableDayFile = dictationsRoot.appendingPathComponent("Dictations_2026-06-03.md", isDirectory: false)

            try? """
            # Dictations for June 3, 2026

            ## 9:00 AM - Unreadable synthetic row

            Words: 4

            hidden unreadable synthetic row
            """.write(to: unreadableDayFile, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadableDayFile.path)
            _ = try? DictationTranscriptStore.save(
                text: "readable newer dictation row",
                sourceApp: nil,
                delivery: .copied,
                createdAt: recentLoaderDate("2026-06-02T14:00:00Z"),
                directory: dictationsRoot
            )
            _ = try? DictationTranscriptStore.save(
                text: "readable older dictation row",
                sourceApp: nil,
                delivery: .pasted,
                createdAt: recentLoaderDate("2026-06-01T14:00:00Z"),
                directory: dictationsRoot
            )

            let snapshot = await RecentCaptureLoader.load(
                dictationLimit: 2,
                meetingLimit: 0,
                includeDictationCounts: true
            )

            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadableDayFile.path)
            assertEqual(snapshot.dictations.map(\.text), ["readable newer dictation row", "readable older dictation row"], "unreadable newer day files should fail closed without starving older valid dictations")
            assertEqual(snapshot.dictationCounts.total, 2, "unreadable dictation day files should not inflate counts")
        }
    }

    await runSuite("RecentCaptureLoader loads dictations when the meetings folder is missing") {
        await withTemporaryRecentCaptureLibrary(createMeetingsDirectory: false) { captureRoot in
            let dictationsRoot = captureRoot.appendingPathComponent("dictations", isDirectory: true)

            _ = try? DictationTranscriptStore.save(
                text: "fresh dictation row",
                sourceApp: nil,
                delivery: .copied,
                createdAt: recentLoaderDate("2026-05-24T13:00:00Z"),
                directory: dictationsRoot
            )

            let snapshot = await RecentCaptureLoader.load(
                dictationLimit: 1,
                meetingLimit: 1,
                includeDictationCounts: true
            )

            assertEqual(snapshot.meetings.count, 0, "missing meetings folder should fail closed")
            assertEqual(snapshot.dictations.map(\.text), ["fresh dictation row"], "dictation rows should still load without meeting artifacts")
            assertEqual(snapshot.dictationCounts.total, 1, "dictation counts should still use the existing dictation folder")
        }
    }

    await runSuite("RecentCaptureLoader loads meetings when the dictations folder is missing") {
        await withTemporaryRecentCaptureLibrary(createDictationsDirectory: false) { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)

            try? writeRecentLoaderMeeting(
                title: "Fresh Meeting Row",
                date: recentLoaderDate("2026-05-24T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("meeting.md", isDirectory: false)
            )

            let snapshot = await RecentCaptureLoader.load(
                dictationLimit: 1,
                meetingLimit: 1,
                includeDictationCounts: true
            )

            assertEqual(snapshot.meetings.map(\.title), ["Fresh Meeting Row"], "meeting rows should still load without dictation artifacts")
            assertEqual(snapshot.dictations.count, 0, "missing dictations folder should fail closed")
            assertEqual(snapshot.dictationCounts.total, 0, "counts should stay zero when the dictation folder is absent")
        }
    }

    await runSuite("RecentCaptureLoader returns an empty snapshot when capture folders are absent") {
        await withTemporaryRecentCaptureLibrary(
            createMeetingsDirectory: false,
            createDictationsDirectory: false
        ) { _ in
            let snapshot = await RecentCaptureLoader.load(
                dictationLimit: 3,
                meetingLimit: 3,
                includeDictationCounts: true
            )

            assertEqual(snapshot.meetings.count, 0, "missing meeting storage should not surface stale rows")
            assertEqual(snapshot.dictations.count, 0, "missing dictation storage should not surface stale rows")
            assertEqual(snapshot.dictationCounts.total, 0, "missing dictation storage should report zero total entries")
            assertEqual(snapshot.dictationCounts.totalWords, 0, "missing dictation storage should report zero dictated words")
        }
    }

    await runSuite("RecentCaptureLoader ignores unrelated capture root siblings") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            let dictationsRoot = captureRoot.appendingPathComponent("dictations", isDirectory: true)

            try? "not a capture artifact".write(
                to: captureRoot.appendingPathComponent("README.md", isDirectory: false),
                atomically: true,
                encoding: .utf8
            )
            try? FileManager.default.createDirectory(
                at: captureRoot.appendingPathComponent("scratch", isDirectory: true),
                withIntermediateDirectories: true
            )
            try? writeRecentLoaderMeeting(
                title: "Visible Meeting",
                date: recentLoaderDate("2026-05-25T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("meeting.md", isDirectory: false)
            )
            _ = try? DictationTranscriptStore.save(
                text: "visible dictation row",
                sourceApp: nil,
                delivery: .copied,
                createdAt: recentLoaderDate("2026-05-25T13:00:00Z"),
                directory: dictationsRoot
            )

            let snapshot = await RecentCaptureLoader.load(
                dictationLimit: 1,
                meetingLimit: 1,
                includeDictationCounts: true
            )

            assertEqual(snapshot.meetings.map(\.title), ["Visible Meeting"], "capture-root clutter should not hide valid meeting rows")
            assertEqual(snapshot.dictations.map(\.text), ["visible dictation row"], "capture-root clutter should not hide valid dictations")
            assertEqual(snapshot.dictationCounts.total, 1, "capture-root clutter should not affect dictation counts")
        }
    }

    await runSuite("RecentCaptureLoader loads dictations when the meetings path is a file") {
        await withTemporaryRecentCaptureLibrary(createMeetingsDirectory: false) { captureRoot in
            let meetingsPath = captureRoot.appendingPathComponent("meetings", isDirectory: false)
            let dictationsRoot = captureRoot.appendingPathComponent("dictations", isDirectory: true)
            FileManager.default.createFile(atPath: meetingsPath.path, contents: Data("not a directory".utf8))
            _ = try? DictationTranscriptStore.save(
                text: "resilient dictation row",
                sourceApp: nil,
                delivery: .copied,
                createdAt: recentLoaderDate("2026-05-26T13:00:00Z"),
                directory: dictationsRoot
            )

            let snapshot = await RecentCaptureLoader.load(
                dictationLimit: 1,
                meetingLimit: 1,
                includeDictationCounts: true
            )

            assertEqual(snapshot.meetings.count, 0, "file-shaped meeting storage should fail closed")
            assertEqual(snapshot.dictations.map(\.text), ["resilient dictation row"], "dictations should still load when meeting storage is damaged")
            assertEqual(snapshot.dictationCounts.total, 1, "dictation counts should still load when meeting storage is damaged")
        }
    }

    await runSuite("RecentCaptureLoader loads meetings when the dictations path is a file") {
        await withTemporaryRecentCaptureLibrary(createDictationsDirectory: false) { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            let dictationsPath = captureRoot.appendingPathComponent("dictations", isDirectory: false)
            FileManager.default.createFile(atPath: dictationsPath.path, contents: Data("not a directory".utf8))
            try? writeRecentLoaderMeeting(
                title: "Resilient Meeting Row",
                date: recentLoaderDate("2026-05-26T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("meeting.md", isDirectory: false)
            )

            let snapshot = await RecentCaptureLoader.load(
                dictationLimit: 1,
                meetingLimit: 1,
                includeDictationCounts: true
            )

            assertEqual(snapshot.meetings.map(\.title), ["Resilient Meeting Row"], "meetings should still load when dictation storage is damaged")
            assertEqual(snapshot.dictations.count, 0, "file-shaped dictation storage should fail closed for rows")
            assertEqual(snapshot.dictationCounts.total, 0, "file-shaped dictation storage should fail closed for counts")
        }
    }

    await runSuite("RecentCaptureLoader count-only loads fail closed when the dictations path is a file") {
        await withTemporaryRecentCaptureLibrary(createDictationsDirectory: false) { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            let dictationsPath = captureRoot.appendingPathComponent("dictations", isDirectory: false)
            FileManager.default.createFile(atPath: dictationsPath.path, contents: Data("not a directory".utf8))
            try? writeRecentLoaderMeeting(
                title: "Hidden By Count Only",
                date: recentLoaderDate("2026-05-27T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("meeting.md", isDirectory: false)
            )

            let snapshot = await RecentCaptureLoader.load(
                dictationLimit: 0,
                meetingLimit: 0,
                includeDictationCounts: true
            )

            assertEqual(snapshot.meetings.count, 0, "count-only loads should not return meeting rows")
            assertEqual(snapshot.dictations.count, 0, "count-only loads should not return dictation rows")
            assertEqual(snapshot.dictationCounts.total, 0, "file-shaped dictation storage should report zero total entries")
            assertEqual(snapshot.dictationCounts.totalWords, 0, "file-shaped dictation storage should report zero dictated words")
        }
    }

    await runSuite("RecentMeetingsScanner returns empty when the meetings path is not a directory") {
        await withTemporaryRecentCaptureLibrary(createMeetingsDirectory: false) { captureRoot in
            let meetingsPath = captureRoot.appendingPathComponent("meetings", isDirectory: false)
            FileManager.default.createFile(atPath: meetingsPath.path, contents: Data("not a directory".utf8))

            let meetings = RecentMeetingsScanner.loadRecent(limit: 3)

            assertEqual(meetings.count, 0, "a file at the meetings path should fail closed instead of scanning siblings")
        }
    }

    await runSuite("RecentMeetingsScanner ignores agent docs hidden files and markdown directories") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            let directoryShapedMarkdown = meetingsRoot.appendingPathComponent("folder.md", isDirectory: true)

            try? writeRecentLoaderMeeting(
                title: "Included Meeting",
                date: recentLoaderDate("2026-05-19T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("included.md", isDirectory: false)
            )
            try? writeRecentLoaderMeeting(
                title: "Agent Doc",
                date: recentLoaderDate("2026-05-20T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("AGENT.md", isDirectory: false)
            )
            try? writeRecentLoaderMeeting(
                title: "Claude Doc",
                date: recentLoaderDate("2026-05-21T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("CLAUDE.md", isDirectory: false)
            )
            try? writeRecentLoaderMeeting(
                title: "Hidden Meeting",
                date: recentLoaderDate("2026-05-22T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent(".hidden.md", isDirectory: false)
            )
            try? FileManager.default.createDirectory(at: directoryShapedMarkdown, withIntermediateDirectories: false)

            let meetings = RecentMeetingsScanner.loadRecent(limit: 5)

            assertEqual(meetings.map(\.title), ["Included Meeting"], "scanner should only surface real meeting markdown")
        }
    }

    await runSuite("RecentMeetingsScanner keeps retained audio recoverable with pending speaker review") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            let transcriptURL = meetingsRoot.appendingPathComponent("audio-review.md", isDirectory: false)

            try? writeRecentLoaderMeeting(
                title: "Synthetic Audio Row",
                date: recentLoaderDate("2026-05-23T14:00:00Z"),
                to: transcriptURL,
                micLabel: "Speaker 1"
            )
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

            let meetings = RecentMeetingsScanner.loadRecent(limit: 1)

            assertEqual(meetings.map(\.title), ["Synthetic Audio Row"], "scanner should keep the valid meeting row")
            assertEqual(meetings.first?.audio?.urls.map(\.lastPathComponent), ["system_audio.wav", "microphone.wav"], "scanner should attach retained meeting audio")
            assertEqual(meetings.first?.speakerStatus, .needsReview(1), "scanner should keep speaker review metadata from the transcript")
            assertTrue(
                meetings.first?.audio?.retranscriptionInput != nil,
                "pending speaker review should keep retained system audio available for replacement transcription"
            )
            assertTrue(
                RecentMeetingRetranscriptionMenuActionPolicy.isEnabled(globalUnavailableReason: nil),
                "a stranded review row should keep its re-transcription action enabled when no live work is active"
            )
        }
    }

    await runSuite("RecentMeetingsScanner returns empty for non-positive limits") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)

            try? writeRecentLoaderMeeting(
                title: "Synthetic Limited Row",
                date: recentLoaderDate("2026-05-23T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("limited.md", isDirectory: false)
            )

            assertEqual(RecentMeetingsScanner.loadRecent(limit: 0).count, 0, "zero meeting limit should not load rows")
            assertEqual(RecentMeetingsScanner.loadRecent(limit: -1).count, 0, "negative meeting limit should not load rows")
        }
    }

    await runSuite("RecentMeetingsScanner fills the limit after skipping malformed newer candidates") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            let plainMarkdown = meetingsRoot.appendingPathComponent("newer-note.md", isDirectory: false)

            try? "# Synthetic note\n\nNot a meeting transcript.\n".write(to: plainMarkdown, atomically: true, encoding: .utf8)
            setRecentLoaderFileDate(recentLoaderDate("2026-05-22T14:00:00Z"), at: plainMarkdown)
            try? writeRecentLoaderMeeting(
                title: "Valid Meeting A",
                date: recentLoaderDate("2026-05-21T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("valid-a.md", isDirectory: false)
            )
            try? writeRecentLoaderMeeting(
                title: "Valid Meeting B",
                date: recentLoaderDate("2026-05-20T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("valid-b.md", isDirectory: false)
            )

            let meetings = RecentMeetingsScanner.loadRecent(limit: 2)

            assertEqual(meetings.map(\.title), ["Valid Meeting A", "Valid Meeting B"], "bad newer markdown should not starve older valid meeting rows")
        }
    }

    await runSuite("RecentMeetingsScanner orders rows by filesystem recency but exposes frontmatter dates") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            let freshFileDate = recentLoaderDate("2026-05-29T14:00:00Z")
            let olderFileDate = recentLoaderDate("2026-05-28T14:00:00Z")
            let freshRecordedAt = recentLoaderFrontmatterDate("2026-05-01 14:00:00")

            try? writeRecentLoaderMeeting(
                title: "Fresh Copied Meeting",
                date: recentLoaderDate("2026-05-01T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("fresh-copy.md", isDirectory: false),
                fileDate: freshFileDate
            )
            try? writeRecentLoaderMeeting(
                title: "Older Newer-Frontmatter Meeting",
                date: recentLoaderDate("2026-05-30T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("older-frontmatter.md", isDirectory: false),
                fileDate: olderFileDate
            )

            let meetings = RecentMeetingsScanner.loadRecent(limit: 2)

            assertEqual(meetings.map(\.title), ["Fresh Copied Meeting", "Older Newer-Frontmatter Meeting"], "Home recency should follow filesystem dates, not stale or future transcript metadata")
            assertEqual(meetings.first?.date, freshRecordedAt, "meeting row dates should use frontmatter recording time so Home grouping does not move touched retranscripts to Today")
            assertEqual(meetings.first?.startDate, freshRecordedAt, "row start date should match the frontmatter recording time")
        }
    }

    await runSuite("RecentMeetingsScanner lists imports by import time and reads the speech model") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            let recordedAt = recentLoaderFrontmatterDate("2026-05-01 14:00:00")
            let importedAt = recentLoaderDate("2026-05-29T14:00:00Z")
            try? writeRecentLoaderMeeting(
                title: "Old Lecture",
                date: recentLoaderDate("2026-05-01T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("old-lecture.md", isDirectory: false),
                fileDate: importedAt,
                extraFrontmatterLines: [
                    "transcription_engine: apple_speech_local",
                    "imported_at: 2026-05-29T14:00:00Z"
                ]
            )

            for pass in ["cold", "warm"] {
                let meetings = RecentMeetingsScanner.loadRecent(limit: 1)
                assertEqual(meetings.first?.listDate, importedAt, "\(pass): Home lists an import by when it was imported, not weeks back")
                assertEqual(meetings.first?.date, recordedAt, "\(pass): Today and copy-for-agents keep the original recording time")
                assertEqual(meetings.first?.startDate, recordedAt, "\(pass): the row still shows the original recording time")
                assertEqual(meetings.first?.transcriptionEngine, "apple_speech_local", "\(pass): the row knows which model made it")
            }
        }
    }

    await runSuite("RecentMeetingsScanner fills the limit after skipping dictation markdown in meetings storage") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            let dictationMarkdown = meetingsRoot.appendingPathComponent("Dictations_2026-05-31.md", isDirectory: false)

            try? """
            ---
            title: "Dictations for May 31, 2026"
            date: 2026-05-31
            capture_type: dictation_day
            ---

            # Dictations for May 31, 2026
            """.write(to: dictationMarkdown, atomically: true, encoding: .utf8)
            setRecentLoaderFileDate(recentLoaderDate("2026-05-31T14:00:00Z"), at: dictationMarkdown)
            try? writeRecentLoaderMeeting(
                title: "Valid Meeting C",
                date: recentLoaderDate("2026-05-30T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("valid-c.md", isDirectory: false)
            )
            try? writeRecentLoaderMeeting(
                title: "Valid Meeting D",
                date: recentLoaderDate("2026-05-29T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("valid-d.md", isDirectory: false)
            )

            let meetings = RecentMeetingsScanner.loadRecent(limit: 2)

            assertEqual(meetings.map(\.title), ["Valid Meeting C", "Valid Meeting D"], "non-meeting markdown in the meetings folder should not consume Home meeting slots")
        }
    }

    await runSuite("RecentMeetingsScanner fills the limit after skipping unreadable newer candidates") {
        await withTemporaryRecentCaptureLibrary { captureRoot in
            let meetingsRoot = captureRoot.appendingPathComponent("meetings", isDirectory: true)
            let unreadableMeeting = meetingsRoot.appendingPathComponent("unreadable.md", isDirectory: false)

            try? writeRecentLoaderMeeting(
                title: "Unreadable Meeting",
                date: recentLoaderDate("2026-05-31T14:00:00Z"),
                to: unreadableMeeting
            )
            try? FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadableMeeting.path)
            try? writeRecentLoaderMeeting(
                title: "Valid Meeting E",
                date: recentLoaderDate("2026-05-30T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("valid-e.md", isDirectory: false)
            )
            try? writeRecentLoaderMeeting(
                title: "Valid Meeting F",
                date: recentLoaderDate("2026-05-29T14:00:00Z"),
                to: meetingsRoot.appendingPathComponent("valid-f.md", isDirectory: false)
            )

            let meetings = RecentMeetingsScanner.loadRecent(limit: 2)

            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadableMeeting.path)
            assertEqual(meetings.map(\.title), ["Valid Meeting E", "Valid Meeting F"], "unreadable newer markdown should fail closed without starving valid meeting rows")
        }
    }
}

private func sampleRecentMeetingTitleItem(
    title: String,
    transcriptURL: URL = FileManager.default.temporaryDirectory.appendingPathComponent("synthetic-meeting.md"),
    audio: MeetingAudioAttachment? = nil
) -> RecentMeetingItem {
    RecentMeetingItem(
        title: title,
        date: Date(timeIntervalSinceReferenceDate: 10),
        startDate: nil,
        endDate: nil,
        transcriptURL: transcriptURL,
        audio: audio,
        speakerStatus: .ready
    )
}

private func withTemporaryRecentCaptureLibrary(
    createMeetingsDirectory: Bool = true,
    createDictationsDirectory: Bool = true,
    _ body: (URL) async -> Void
) async {
    let fm = FileManager.default
    let root = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
        .appendingPathComponent("build/recent-capture-loader-tests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let captureRoot = root.appendingPathComponent("captures", isDirectory: true)
    let previous = UserDefaults.standard.object(forKey: TranscriptedStoragePreferences.captureLibraryLocationKey)

    try? fm.createDirectory(at: captureRoot, withIntermediateDirectories: true)
    if createMeetingsDirectory {
        try? fm.createDirectory(
            at: captureRoot.appendingPathComponent("meetings", isDirectory: true),
            withIntermediateDirectories: true
        )
    }
    if createDictationsDirectory {
        try? fm.createDirectory(
            at: captureRoot.appendingPathComponent("dictations", isDirectory: true),
            withIntermediateDirectories: true
        )
    }
    UserDefaults.standard.set(captureRoot.path, forKey: TranscriptedStoragePreferences.captureLibraryLocationKey)

    await body(captureRoot)

    if let previous {
        UserDefaults.standard.set(previous, forKey: TranscriptedStoragePreferences.captureLibraryLocationKey)
    } else {
        UserDefaults.standard.removeObject(forKey: TranscriptedStoragePreferences.captureLibraryLocationKey)
    }
    _ = fm.transcriptedCaptureLibraryDir
    try? fm.removeItem(at: root)
}

private func writeRecentLoaderMeeting(
    title: String,
    date: Date,
    to url: URL,
    fileDate: Date? = nil,
    micLabel: String = "You",
    systemLabel: String = "Remote Participant",
    extraFrontmatterLines: [String] = []
) throws {
    let extraFrontmatter = extraFrontmatterLines.isEmpty
        ? ""
        : extraFrontmatterLines.joined(separator: "\n") + "\n"
    let markdown = """
    ---
    title: "\(title)"
    capture_type: meeting
    date: "\(recentLoaderFormat(date, "yyyy-MM-dd"))"
    time: "\(recentLoaderFormat(date, "HH:mm:ss"))"
    duration: "10:00"
    total_word_count: 5
    mic_utterances: 1
    system_utterances: 1
    \(extraFrontmatter)---

    # \(title)

    ## Transcript

    **00:01** [Mic/\(micLabel)]
    Synthetic test meeting.

    **00:04** [System/\(systemLabel)]
    Synthetic response.
    """
    try markdown.write(to: url, atomically: true, encoding: .utf8)
    setRecentLoaderFileDate(fileDate ?? date, at: url)
}

private func setRecentLoaderFileDate(_ date: Date, at url: URL) {
    try? FileManager.default.setAttributes(
        [.creationDate: date, .modificationDate: date],
        ofItemAtPath: url.path
    )
}

private func recentLoaderDate(_ string: String) -> Date {
    ISO8601DateFormatter().date(from: string) ?? Date(timeIntervalSince1970: 0)
}

private func recentLoaderFrontmatterDate(_ string: String) -> Date {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return formatter.date(from: string) ?? Date(timeIntervalSince1970: 0)
}

private func recentLoaderFormat(_ date: Date, _ pattern: String) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = pattern
    return formatter.string(from: date)
}
