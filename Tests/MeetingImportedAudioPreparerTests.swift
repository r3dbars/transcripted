import AVFoundation
import Foundation
import UniformTypeIdentifiers

func testMeetingImportedAudioPreparer() async {
    await runSuite("MeetingImportedAudioPreparer gives a stable missing-file error") {
        let root = temporaryImportAudioPreparerRoot()
        let sourceURL = root.appendingPathComponent("missing.m4a")
        let scratchURL = root.appendingPathComponent("scratch", isDirectory: true)

        await assertImportedAudioPreparationError(
            .fileMissing,
            sourceURL: sourceURL,
            scratchURL: scratchURL
        )
    }

    await runSuite("MeetingImportedAudioPreparer rejects folders with import-specific copy") {
        let root = temporaryImportAudioPreparerRoot()
        let sourceURL = root.appendingPathComponent("folder.wav", isDirectory: true)
        let scratchURL = root.appendingPathComponent("scratch", isDirectory: true)
        try! FileManager.default.createDirectory(at: sourceURL, withIntermediateDirectories: true)

        await assertImportedAudioPreparationError(
            .notRegularFile,
            sourceURL: sourceURL,
            scratchURL: scratchURL
        )
    }

    await runSuite("MeetingImportedAudioPreparer rejects non-audio files before copying") {
        let root = temporaryImportAudioPreparerRoot()
        let sourceURL = root.appendingPathComponent("notes.txt")
        let scratchURL = root.appendingPathComponent("scratch", isDirectory: true)
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try! "not audio".write(to: sourceURL, atomically: true, encoding: .utf8)

        await assertImportedAudioPreparationError(
            .unsupportedAudioType,
            sourceURL: sourceURL,
            scratchURL: scratchURL
        )
    }

    await runSuite("MeetingImportedAudioPreparer copies audio-looking files into scratch") {
        let root = temporaryImportAudioPreparerRoot()
        let sourceURL = root.appendingPathComponent("Customer_Call-1.wav")
        let scratchURL = root.appendingPathComponent("scratch", isDirectory: true)
        let sourceRecordingDate = Date(timeIntervalSince1970: 1_704_067_200)
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: sourceURL.path, contents: Data([0, 1, 2, 3]))
        try! FileManager.default.setAttributes(
            [
                .creationDate: sourceRecordingDate,
                .modificationDate: sourceRecordingDate.addingTimeInterval(86_400),
                .posixPermissions: 0o644
            ],
            ofItemAtPath: sourceURL.path
        )

        let prepared = try! await MeetingImportedAudioPreparer.prepareImportedAudio(
            from: sourceURL,
            scratchDirectory: scratchURL
        )

        assertTrue(
            FileManager.default.fileExists(atPath: prepared.copiedAudioURL.path),
            "audio import should copy the selected file into app-owned scratch"
        )
        assertEqual(prepared.copiedAudioURL.deletingPathExtension().lastPathComponent.hasPrefix("imported-"), true, "scratch filenames should be app-owned")
        assertEqual(prepared.suggestedTitle, "Customer Call 1", "import title should come from the selected filename")
        assertEqual(
            prepared.recordingDate.timeIntervalSince1970.rounded(), sourceRecordingDate.timeIntervalSince1970,
            "import metadata should use the source file creation date instead of the scratch-copy date"
        )
        assertEqual(
            importedAudioFilePermissions(of: prepared.copiedAudioURL),
            NSNumber(value: 0o600),
            "scratch copy should be restricted to the owner"
        )
        assertEqual(
            importedAudioFilePermissions(of: sourceURL),
            NSNumber(value: 0o644),
            "preparing imported audio should not mutate the user's source file permissions"
        )
    }

    await runSuite("MeetingImportedAudioPreparer titles a saved dictation recording plainly") {
        // Transcribe It on a dictation message imports the recovery WAV,
        // which is named for the session id.
        let root = temporaryImportAudioPreparerRoot()
        let scratchURL = root.appendingPathComponent("scratch", isDirectory: true)
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dictationURL = root.appendingPathComponent(
            "dictation_\(UUID().uuidString.lowercased()).wav"
        )
        let lookalikeURL = root.appendingPathComponent("dictation_notes.wav")
        for url in [dictationURL, lookalikeURL] {
            FileManager.default.createFile(atPath: url.path, contents: Data([0, 1, 2, 3]))
        }

        let dictation = try! await MeetingImportedAudioPreparer.prepareImportedAudio(
            from: dictationURL,
            scratchDirectory: scratchURL
        )
        let lookalike = try! await MeetingImportedAudioPreparer.prepareImportedAudio(
            from: lookalikeURL,
            scratchDirectory: scratchURL
        )

        assertEqual(dictation.suggestedTitle, "Saved dictation", "a recovered dictation must not be titled with its session id")
        assertEqual(lookalike.suggestedTitle, "dictation notes", "only the session-id filename gets the special title")
    }

    runSuite("MeetingImportedAudioPreparer accepts common movie recording types") {
        assertEqual(
            try! MeetingImportedAudioPreparer.importMediaKind(for: .mpeg4Movie),
            .audiovisual,
            "MP4 movie recordings should be eligible for audio extraction"
        )
        assertEqual(
            try! MeetingImportedAudioPreparer.importMediaKind(for: .quickTimeMovie),
            .audiovisual,
            "MOV movie recordings should be eligible for audio extraction"
        )
        assertEqual(
            try! MeetingImportedAudioPreparer.importMediaKind(for: .mpeg4Audio),
            .audio,
            "M4A audio imports should keep the normal copy path"
        )
    }

    await runSuite("MeetingImportedAudioPreparer extracts audio-bearing movie containers into scratch") {
        let root = temporaryImportAudioPreparerRoot()
        let sourceURL = root.appendingPathComponent("Zoom_Local_Recording.mp4")
        let scratchURL = root.appendingPathComponent("scratch", isDirectory: true)
        let sourceRecordingDate = Date(timeIntervalSince1970: 1_704_153_600)
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try! writeSilentMPEG4AudioFixture(toMovieURL: sourceURL)
        try! FileManager.default.setAttributes(
            [
                .creationDate: sourceRecordingDate,
                .modificationDate: sourceRecordingDate,
                .posixPermissions: 0o644
            ],
            ofItemAtPath: sourceURL.path
        )

        let prepared = try! await MeetingImportedAudioPreparer.prepareImportedAudio(
            from: sourceURL,
            scratchDirectory: scratchURL
        )

        assertTrue(
            FileManager.default.fileExists(atPath: prepared.copiedAudioURL.path),
            "movie import should write an extracted audio file into app-owned scratch"
        )
        assertEqual(prepared.copiedAudioURL.pathExtension.lowercased(), "m4a", "movie imports should transcode to m4a for transcription")
        assertEqual(prepared.suggestedTitle, "Zoom Local Recording", "import title should still come from the selected movie filename")
        assertEqual(
            importedAudioFilePermissions(of: prepared.copiedAudioURL),
            NSNumber(value: 0o600),
            "extracted movie audio should be restricted to the owner"
        )
        assertEqual(
            importedAudioFilePermissions(of: sourceURL),
            NSNumber(value: 0o644),
            "preparing movie imports should not mutate the user's source file permissions"
        )

        let extractedAsset = AVURLAsset(url: prepared.copiedAudioURL)
        let extractedTracks = try! await extractedAsset.loadTracks(withMediaType: .audio)
        assertFalse(extractedTracks.isEmpty, "extracted scratch audio should have a readable audio track")
    }

    await runSuite("MeetingImportedAudioPreparer rejects movie containers without audio") {
        let root = temporaryImportAudioPreparerRoot()
        let sourceURL = root.appendingPathComponent("screen_share_only.mov")
        let scratchURL = root.appendingPathComponent("scratch", isDirectory: true)
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: sourceURL.path, contents: Data())

        await assertImportedAudioPreparationError(
            .unsupportedAudioType,
            sourceURL: sourceURL,
            scratchURL: scratchURL
        )

        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: scratchURL.path)) ?? []
        assertTrue(
            leftovers.filter { $0.hasPrefix("imported-") }.isEmpty,
            "unsupported movie imports must not leave scratch audio behind"
        )
    }

    runSuite("MeetingImportedAudioPreparer keeps timezone-less metadata on the local calendar day") {
        let localTimeZone = TimeZone(secondsFromGMT: -6 * 60 * 60)!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = localTimeZone

        let dateOnly = ImportedRecordingDate.parseMetadataDate(
            "2025-02-03",
            defaultTimeZone: localTimeZone
        )!
        assertEqual(calendar.component(.year, from: dateOnly), 2025, "date-only metadata should keep the local year")
        assertEqual(calendar.component(.month, from: dateOnly), 2, "date-only metadata should keep the local month")
        assertEqual(calendar.component(.day, from: dateOnly), 3, "date-only metadata should not shift to the previous local day")

        let localDateTime = ImportedRecordingDate.parseMetadataDate(
            "2025-02-03 09:15:00",
            defaultTimeZone: localTimeZone
        )!
        assertEqual(calendar.component(.day, from: localDateTime), 3, "timezone-less datetime should keep the local day")
        assertEqual(calendar.component(.hour, from: localDateTime), 9, "timezone-less datetime should keep the local hour")
        assertEqual(calendar.component(.minute, from: localDateTime), 15, "timezone-less datetime should keep the local minute")
    }

    await runSuite("MeetingImportedAudioPreparer prefers string metadata before AVFoundation dateValue") {
        let localTimeZone = TimeZone(secondsFromGMT: -6 * 60 * 60)!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = localTimeZone
        let item = AVMutableMetadataItem()
        item.identifier = .commonIdentifierCreationDate
        item.value = "2025-02-03" as NSString

        let parsed = await ImportedRecordingDate.metadataDate(
            item,
            defaultTimeZone: localTimeZone
        )!

        assertEqual(calendar.component(.year, from: parsed), 2025, "string metadata should not use AVFoundation's bogus dateValue")
        assertEqual(calendar.component(.month, from: parsed), 2, "string metadata should preserve the month")
        assertEqual(calendar.component(.day, from: parsed), 3, "string metadata should preserve the local day")
    }

    runSuite("MeetingImportedAudioPreparer parses ISO8601 metadata with fractional seconds and Z suffix") {
        let utc = TimeZone(secondsFromGMT: 0)!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc

        let parsed = ImportedRecordingDate.parseMetadataDate(
            "2025-02-03T09:15:00.500Z",
            defaultTimeZone: utc
        )!

        assertEqual(calendar.component(.year, from: parsed), 2025, "fractional ISO date should parse the year")
        assertEqual(calendar.component(.month, from: parsed), 2, "fractional ISO date should parse the month")
        assertEqual(calendar.component(.day, from: parsed), 3, "fractional ISO date should parse the day")
        assertEqual(calendar.component(.hour, from: parsed), 9, "fractional ISO date should parse the UTC hour")
        assertEqual(calendar.component(.minute, from: parsed), 15, "fractional ISO date should parse the minute")
    }

    runSuite("MeetingImportedAudioPreparer honors explicit ISO8601 timezone offsets") {
        let utc = TimeZone(secondsFromGMT: 0)!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc

        // 2025-02-03 09:15:00 at -05:00 is 2025-02-03 14:15:00 UTC.
        let parsed = ImportedRecordingDate.parseMetadataDate(
            "2025-02-03T09:15:00-0500",
            defaultTimeZone: utc
        )!

        assertEqual(calendar.component(.day, from: parsed), 3, "explicit-offset ISO date should keep the calendar day in UTC")
        assertEqual(calendar.component(.hour, from: parsed), 14, "explicit-offset ISO date should resolve into UTC, not the default timezone")
    }

    runSuite("MeetingImportedAudioPreparer rejects empty and unparseable metadata strings") {
        let utc = TimeZone(secondsFromGMT: 0)!

        assertNil(
            ImportedRecordingDate.parseMetadataDate("", defaultTimeZone: utc),
            "empty metadata strings should not produce a date"
        )
        assertNil(
            ImportedRecordingDate.parseMetadataDate("   \n\t  ", defaultTimeZone: utc),
            "whitespace-only metadata should not produce a date"
        )
        assertNil(
            ImportedRecordingDate.parseMetadataDate("banana", defaultTimeZone: utc),
            "unrecognized tokens should not produce a date so the resolver falls back to the file system"
        )
    }

    runSuite("MeetingImportedAudioPreparer treats only genuine recording tags as recording dates") {
        assertTrue(
            ImportedRecordingDate.isRecordingDateMetadata(keyString: "comn/creationdate"),
            "the common creation-date tag is a recording date"
        )
        assertTrue(
            ImportedRecordingDate.isRecordingDateMetadata(keyString: "id3/tdrc recordingtime"),
            "the ID3 recording-time frame is a recording date"
        )
        assertTrue(
            ImportedRecordingDate.isRecordingDateMetadata(keyString: "quicktimemetadatacreationdate"),
            "the QuickTime creation-date tag is a recording date"
        )
        assertFalse(
            ImportedRecordingDate.isRecordingDateMetadata(keyString: "itsk/purchasedate"),
            "an iTunes purchase date must never be treated as the recording date"
        )
        assertFalse(
            ImportedRecordingDate.isRecordingDateMetadata(keyString: "id3/tenc encodingtime"),
            "an encode time must never be treated as the recording date"
        )
        assertFalse(
            ImportedRecordingDate.isRecordingDateMetadata(keyString: "id3/tdtg taggingtime"),
            "a tagging time must never be treated as the recording date"
        )
        assertFalse(
            ImportedRecordingDate.isRecordingDateMetadata(keyString: "id3/tdrl releasetime"),
            "a release date must never be treated as the recording date"
        )
        assertFalse(
            ImportedRecordingDate.isRecordingDateMetadata(keyString: "albumreleasedate"),
            "an album release date must never be treated as the recording date"
        )
        assertFalse(
            ImportedRecordingDate.isRecordingDateMetadata(keyString: "modificationdate"),
            "a modification date is not a recording date for matching purposes"
        )
        assertFalse(
            ImportedRecordingDate.isRecordingDateMetadata(keyString: "title"),
            "non-date metadata is not a recording date"
        )
    }

    runSuite("MeetingImportedAudioPreparer ranks explicit creation tags above looser recording tags") {
        assertEqual(
            ImportedRecordingDate.recordingDatePriority(forKeyString: "comn/creationdate"),
            0,
            "explicit creation tags rank highest"
        )
        assertEqual(
            ImportedRecordingDate.recordingDatePriority(forKeyString: "id3/tdrc recordingtime"),
            1,
            "recording-time tags rank below explicit creation tags"
        )
        assertEqual(
            ImportedRecordingDate.recordingDatePriority(forKeyString: "somethingelse"),
            2,
            "anything else ranks last"
        )
    }

    runSuite("MeetingImportedAudioPreparer uses the earliest reliable file-system timestamp") {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let recordedDay = now.addingTimeInterval(-90 * 86_400)
        let laterEdit = recordedDay.addingTimeInterval(3_600)
        let dummy = URL(fileURLWithPath: "/dev/null")

        let resolved = ImportedRecordingDate.reliableFilesystemDate(
            from: dummy,
            sourceAttributes: [.creationDate: recordedDay, .modificationDate: laterEdit],
            now: now
        )
        assertNotNil(resolved, "an old creation date is reliable")
        assertEqual(
            resolved!, recordedDay,
            "the earliest reliable timestamp should win"
        )
    }

    runSuite("MeetingImportedAudioPreparer ignores a copy-time creation date but keeps a preserved mtime") {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let copyTime = now.addingTimeInterval(-5)
        let originalRecording = now.addingTimeInterval(-30 * 86_400)
        let dummy = URL(fileURLWithPath: "/dev/null")

        let resolved = ImportedRecordingDate.reliableFilesystemDate(
            from: dummy,
            sourceAttributes: [.creationDate: copyTime, .modificationDate: originalRecording],
            now: now
        )
        assertNotNil(resolved, "a preserved modification date is still usable")
        assertEqual(
            resolved!, originalRecording,
            "a copy-time creation date must not win over the preserved recording time"
        )
    }

    runSuite("MeetingImportedAudioPreparer reports no reliable date when every timestamp is the import act") {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let dummy = URL(fileURLWithPath: "/dev/null")

        let resolved = ImportedRecordingDate.reliableFilesystemDate(
            from: dummy,
            sourceAttributes: [
                .creationDate: now.addingTimeInterval(-3),
                .modificationDate: now.addingTimeInterval(-1)
            ],
            now: now
        )
        assertNil(
            resolved,
            "a freshly downloaded file has no reliable source date, so the caller falls back to the import date"
        )
    }

    runSuite("MeetingImportedAudioPreparer rejects implausible embedded dates") {
        let now = Date(timeIntervalSince1970: 2_000_000_000)

        assertTrue(
            ImportedRecordingDate.isPlausibleEmbeddedDate(now.addingTimeInterval(-30 * 86_400), now: now),
            "a recent embedded recording date is plausible"
        )
        assertTrue(
            ImportedRecordingDate.isPlausibleEmbeddedDate(now.addingTimeInterval(30), now: now),
            "minor forward clock skew should still be accepted"
        )
        assertFalse(
            ImportedRecordingDate.isPlausibleEmbeddedDate(Date(timeIntervalSince1970: 0), now: now),
            "the 1970 Unix epoch is a sentinel, not a recording date"
        )
        assertFalse(
            ImportedRecordingDate.isPlausibleEmbeddedDate(Date(timeIntervalSince1970: -2_082_844_800), now: now),
            "the 1904 QuickTime epoch is a sentinel, not a recording date"
        )
        assertFalse(
            ImportedRecordingDate.isPlausibleEmbeddedDate(now.addingTimeInterval(3_600), now: now),
            "a date an hour in the future is never a real recording time"
        )
    }

    await runSuite("MeetingImportedAudioPreparer prefers a preserved recording time over the copy date end-to-end") {
        let root = temporaryImportAudioPreparerRoot()
        let sourceURL = root.appendingPathComponent("Downloaded_Call.wav")
        let scratchURL = root.appendingPathComponent("scratch", isDirectory: true)
        let originalRecording = Date(timeIntervalSince1970: 1_700_000_000)
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: sourceURL.path, contents: Data([0, 1, 2, 3]))
        try! FileManager.default.setAttributes(
            [
                .creationDate: Date(),
                .modificationDate: originalRecording,
                .posixPermissions: 0o644
            ],
            ofItemAtPath: sourceURL.path
        )

        let prepared = try! await MeetingImportedAudioPreparer.prepareImportedAudio(
            from: sourceURL,
            scratchDirectory: scratchURL
        )

        assertEqual(
            prepared.recordingDate.timeIntervalSince1970.rounded(), originalRecording.timeIntervalSince1970,
            "imported audio should use the preserved recording time, not the copy/download date"
        )
    }

    await runSuite("MeetingImportedAudioPreparer cancels an in-flight import and leaves no scratch artifact") {
        let root = temporaryImportAudioPreparerRoot()
        let sourceURL = root.appendingPathComponent("Long_Call.wav")
        let scratchURL = root.appendingPathComponent("scratch", isDirectory: true)
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // A few MB so the chunked copy has real work to interrupt.
        FileManager.default.createFile(
            atPath: sourceURL.path,
            contents: Data(repeating: 7, count: 4 * (1 << 20))
        )

        // Cancelling synchronously before the detached task starts running means
        // the preparer observes cancellation before it copies anything.
        let task = Task.detached {
            try await MeetingImportedAudioPreparer.prepareImportedAudio(
                from: sourceURL,
                scratchDirectory: scratchURL
            )
        }
        task.cancel()

        var threwCancellation = false
        do {
            _ = try await task.value
        } catch is CancellationError {
            threwCancellation = true
        } catch {
            assertTrue(false, "a cancelled import should throw CancellationError, got \(error)")
        }
        assertTrue(threwCancellation, "cancelling an in-flight import should stop the work")

        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: scratchURL.path)) ?? []
        let importedLeftovers = leftovers.filter { $0.hasPrefix("imported-") }
        assertTrue(
            importedLeftovers.isEmpty,
            "a cancelled import must not leave a partial scratch copy behind, found \(importedLeftovers)"
        )
    }

    await runSuite("MeetingImportedAudioPreparer copy removes the partial destination when cancelled") {
        let root = temporaryImportAudioPreparerRoot()
        let sourceURL = root.appendingPathComponent("source.wav")
        let scratchURL = root.appendingPathComponent("scratch", isDirectory: true)
        let destinationURL = scratchURL.appendingPathComponent("imported-partial.wav")
        try! FileManager.default.createDirectory(at: scratchURL, withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: sourceURL.path,
            contents: Data(repeating: 3, count: 4 * (1 << 20))
        )

        let task = Task.detached {
            try MeetingImportedAudioPreparer.copyInterruptibly(
                from: sourceURL,
                to: destinationURL,
                fileManager: FileManager.default,
                chunkSize: 4096
            )
        }
        task.cancel()

        var threwCancellation = false
        do {
            _ = try await task.value
        } catch is CancellationError {
            threwCancellation = true
        } catch {
            assertTrue(false, "a cancelled copy should throw CancellationError, got \(error)")
        }
        assertTrue(threwCancellation, "cancelling the copy should interrupt it")
        assertFalse(
            FileManager.default.fileExists(atPath: destinationURL.path),
            "a cancelled copy must remove the partial destination file"
        )
    }

    runSuite("Imported transcription queue journal survives relaunch until ownership transfers") {
        let root = temporaryImportAudioPreparerRoot()
        let scratchURL = root.appendingPathComponent("scratch", isDirectory: true)
        let journalURL = root.appendingPathComponent("state/queue", isDirectory: true)
        let audioURL = scratchURL.appendingPathComponent("imported-call.wav")
        let id = UUID()
        let recordingDate = Date(timeIntervalSince1970: 1_704_067_200)
        try! FileManager.default.createDirectory(at: scratchURL, withIntermediateDirectories: true)
        try! Data([0, 1, 2, 3]).write(to: audioURL)

        try! ImportedTranscriptionQueueJournalFixture.seedUnleasedQueuedRecord(
            id: id,
            audioURL: audioURL,
            recordingDate: recordingDate,
            enqueuedAt: recordingDate.addingTimeInterval(10),
            sttModelRawValue: "parakeet",
            languageRawValue: "fi",
            journalDirectory: journalURL,
            scratchDirectory: scratchURL
        )

        let recovered = ImportedTranscriptionQueueJournal.load(journalDirectory: journalURL)
        assertEqual(recovered.count, 1, "a fresh journal reader should recover the accepted import")
        assertEqual(recovered.first?.id, id, "recovery should preserve the queued job identity")
        assertEqual(recovered.first?.languageRawValue, "fi", "recovery must keep the import's language rather than reading today's preference")
        assertEqual(recovered.first?.phase, .queued, "a newly accepted import should begin in the queued phase")
        assertNil(recovered.first?.owner, "a queued journal should not claim a live process owner")
        assertEqual(recovered.first?.audioFilename, audioURL.lastPathComponent, "journals should store only the app-owned scratch filename")
        let journalFile = try! FileManager.default.contentsOfDirectory(
            at: journalURL,
            includingPropertiesForKeys: nil
        ).first { $0.pathExtension == "json" }!
        let journalData = try! Data(contentsOf: journalFile)
        assertFalse(
            journalData.range(of: Data("suggestedTitle".utf8)) != nil,
            "recovery journals must not persist an imported title"
        )
        assertEqual(
            recovered.first.flatMap {
                ImportedTranscriptionQueueJournal.audioURL(for: $0, scratchDirectory: scratchURL)
            },
            audioURL,
            "recovery should resolve audio only inside the configured scratch directory"
        )
        assertTrue(
            ImportedTranscriptionQueueJournal.isDuplicate(
                record: recovered[0],
                audioURL: audioURL,
                existingJobIDs: [id],
                existingAudioURLs: []
            ),
            "recovery should recognize an already-enqueued journal by job identity"
        )
        assertTrue(
            ImportedTranscriptionQueueJournal.isDuplicate(
                record: recovered[0],
                audioURL: audioURL,
                existingJobIDs: [],
                existingAudioURLs: [audioURL]
            ),
            "recovery should recognize an already-enqueued journal by normalized audio path"
        )
        let unsafeRecord = ImportedTranscriptionQueueJournalRecord(
            id: UUID(),
            audioFilename: "../outside.wav",
            recordingDate: recordingDate,
            enqueuedAt: recordingDate,
            sttModelRawValue: "parakeet"
        )
        assertNil(
            ImportedTranscriptionQueueJournal.audioURL(
                for: unsafeRecord,
                scratchDirectory: scratchURL
            ),
            "recovery must reject journal paths that escape app-owned scratch"
        )

        let olderSourceNewerQueueID = UUID()
        let olderSourceNewerQueueAudioURL = scratchURL.appendingPathComponent("older-source-newer-queue.wav")
        try! Data([4, 5, 6, 7]).write(to: olderSourceNewerQueueAudioURL)
        try! ImportedTranscriptionQueueJournalFixture.seedUnleasedQueuedRecord(
            id: olderSourceNewerQueueID,
            audioURL: olderSourceNewerQueueAudioURL,
            recordingDate: recordingDate.addingTimeInterval(-86_400),
            enqueuedAt: recordingDate.addingTimeInterval(20),
            sttModelRawValue: "parakeet",
            journalDirectory: journalURL,
            scratchDirectory: scratchURL
        )
        assertEqual(
            ImportedTranscriptionQueueJournal.load(journalDirectory: journalURL).map(\.id),
            [id, olderSourceNewerQueueID],
            "relaunch recovery should preserve enqueue FIFO instead of sorting by source recording date"
        )

        ImportedTranscriptionQueueJournal.remove(id: id, journalDirectory: journalURL)
        ImportedTranscriptionQueueJournal.remove(id: olderSourceNewerQueueID, journalDirectory: journalURL)
        assertTrue(
            ImportedTranscriptionQueueJournal.load(journalDirectory: journalURL).isEmpty,
            "the journal should disappear after transcription or durable failed-queue ownership transfers"
        )
    }

    runSuite("Imported transcription journal lease excludes a second live process and survives owner death") {
        let root = temporaryImportAudioPreparerRoot()
        let scratchURL = root.appendingPathComponent("scratch", isDirectory: true)
        let journalURL = root.appendingPathComponent("state/queue", isDirectory: true)
        let audioURL = scratchURL.appendingPathComponent("lease.wav")
        let id = UUID()
        try! FileManager.default.createDirectory(at: scratchURL, withIntermediateDirectories: true)
        try! Data([0, 1, 2, 3]).write(to: audioURL)
        var firstOwner: ImportedTranscriptionQueueJournalSession? = try! ImportedTranscriptionQueueJournal.createClaimed(
            id: id,
            audioURL: audioURL,
            recordingDate: Date(timeIntervalSince1970: 1_704_067_200),
            sttModelRawValue: "parakeet",
            languageRawValue: "de",
            journalDirectory: journalURL,
            scratchDirectory: scratchURL,
            processIdentifier: 101
        )
        assertNotNil(firstOwner, "the first process should claim the queued import")
        assertEqual(ImportedTranscriptionQueueJournal.load(journalDirectory: journalURL).first?.languageRawValue, "de", "the leased journal must persist its language")
        assertEqual(firstOwner?.phase, .active, "claiming should durably mark the import active")
        assertEqual(
            ImportedTranscriptionQueueJournal.load(journalDirectory: journalURL).first?.owner?.processIdentifier,
            101,
            "initial journal publication should already contain the live lease owner"
        )
        let lockURL = journalURL.appendingPathComponent(
            "import-job-\(id.uuidString).lock",
            isDirectory: false
        )
        assertEqual(
            importedJournalLeaseProbe(lockURL: lockURL, expectLocked: true),
            0,
            "a separate process must be unable to take a live owner's lease"
        )

        firstOwner = nil
        assertEqual(
            importedJournalLeaseProbe(lockURL: lockURL, expectLocked: false),
            0,
            "a separate process should take the lease after the prior owner exits"
        )
        let recoveredOwner = try! ImportedTranscriptionQueueJournal.claim(
            id: id,
            journalDirectory: journalURL,
            processIdentifier: 202
        )
        assertNotNil(recoveredOwner, "the kernel lease should release automatically when the prior owner dies")
        try! FileManager.default.removeItem(at: audioURL)
        recoveredOwner?.scratchCleanupConfirmed()
        assertTrue(
            ImportedTranscriptionQueueJournal.load(journalDirectory: journalURL).isEmpty,
            "confirmed scratch cleanup should retire the journal"
        )
        assertFalse(
            FileManager.default.fileExists(atPath: lockURL.path),
            "terminal journal cleanup should remove its no-longer-needed lease file"
        )
    }

    runSuite("Imported transcription committed phase survives a crash until scratch cleanup") {
        let root = temporaryImportAudioPreparerRoot()
        let scratchURL = root.appendingPathComponent("scratch", isDirectory: true)
        let journalURL = root.appendingPathComponent("state/queue", isDirectory: true)
        let audioURL = scratchURL.appendingPathComponent("committed.wav")
        let id = UUID()
        try! FileManager.default.createDirectory(at: scratchURL, withIntermediateDirectories: true)
        try! Data([0, 1, 2, 3]).write(to: audioURL)
        try! ImportedTranscriptionQueueJournalFixture.seedUnleasedQueuedRecord(
            id: id,
            audioURL: audioURL,
            recordingDate: Date(timeIntervalSince1970: 1_704_067_200),
            sttModelRawValue: "parakeet",
            journalDirectory: journalURL,
            scratchDirectory: scratchURL
        )

        var owner = try! ImportedTranscriptionQueueJournal.claim(id: id, journalDirectory: journalURL)
        owner?.transcriptCommitConfirmed()
        assertEqual(
            ImportedTranscriptionQueueJournal.load(journalDirectory: journalURL).first?.phase,
            .transcriptCommitted,
            "transcript commit should advance the journal without retiring scratch ownership"
        )
        owner = nil

        var cleanupOwner = try! ImportedTranscriptionQueueJournal.claim(id: id, journalDirectory: journalURL)
        assertEqual(cleanupOwner?.phase, .transcriptCommitted, "relaunch should preserve the committed cleanup phase")
        assertEqual(
            ImportedTranscriptionQueueJournal.recoveryAction(
                phase: cleanupOwner?.phase ?? .active
            ),
            .handOffScratch,
            "transcript commit alone must hand off audio intentionally retained after an archive failure"
        )
        assertTrue(
            cleanupOwner?.prepareForScratchCleanup() == true,
            "cleanup intent should become durable before scratch deletion"
        )
        assertEqual(
            ImportedTranscriptionQueueJournal.load(journalDirectory: journalURL).first?.phase,
            .scratchCleanupPending,
            "cleanup authorization should survive a crash before file removal"
        )
        cleanupOwner = nil
        let resumedCleanupOwner = try! ImportedTranscriptionQueueJournal.claim(
            id: id,
            journalDirectory: journalURL
        )
        assertEqual(
            resumedCleanupOwner?.phase,
            .scratchCleanupPending,
            "a new process should resume the authorized cleanup phase without replaying transcription"
        )
        try! FileManager.default.removeItem(at: audioURL)
        resumedCleanupOwner?.scratchCleanupConfirmed()
        assertTrue(
            ImportedTranscriptionQueueJournal.load(journalDirectory: journalURL).isEmpty,
            "the committed journal should retire only after scratch is gone"
        )
    }

    runSuite("Imported transcription recovery decides from the journal phase alone") {
        assertEqual(
            ImportedTranscriptionQueueJournal.recoveryAction(phase: .queued),
            .replayTranscription,
            "an untouched journal has no commit proof, so recovery must replay it"
        )
        assertEqual(
            ImportedTranscriptionQueueJournal.recoveryAction(phase: .active),
            .replayTranscription,
            "recovery should replay only when the journal itself has no commit marker"
        )
        assertEqual(
            ImportedTranscriptionQueueJournal.recoveryAction(phase: .transcriptCommitted),
            .handOffScratch,
            "a committed record without cleanup authorization must receive durable visible ownership from the journal alone"
        )
        assertEqual(
            ImportedTranscriptionQueueJournal.recoveryAction(phase: .scratchCleanupPending),
            .cleanScratch,
            "recovery should finish an authorized cleanup idempotently from the journal alone"
        )
    }

    runSuite("Imported transcription recovery falls back to the legacy filesystem check only when the journal is ambiguous") {
        assertEqual(
            ImportedTranscriptionQueueJournal.legacyRecoveryAction(phase: .active, stableTranscriptExists: true),
            .handOffScratch,
            "a stable transcript identity must hand off uncertain scratch after the Markdown write but before the phase marker — the inherent crash-between-transcript-write-and-journal-update window no single atomic write can close"
        )
        assertEqual(
            ImportedTranscriptionQueueJournal.legacyRecoveryAction(phase: .queued, stableTranscriptExists: true),
            .handOffScratch,
            "a journal written before the phase field existed decodes as .queued; the legacy fallback must still recognize its already-committed transcript"
        )
        assertEqual(
            ImportedTranscriptionQueueJournal.legacyRecoveryAction(phase: .active, stableTranscriptExists: false),
            .replayTranscription,
            "recovery should replay when neither the journal nor the legacy filesystem check shows commit proof"
        )
        assertEqual(
            ImportedTranscriptionQueueJournal.legacyRecoveryAction(phase: .transcriptCommitted, stableTranscriptExists: false),
            .handOffScratch,
            "the legacy fallback must defer entirely to the journal once it already claims commitment, never downgrading a committed phase"
        )
        assertEqual(
            ImportedTranscriptionQueueJournal.legacyRecoveryAction(phase: .scratchCleanupPending, stableTranscriptExists: false),
            .cleanScratch,
            "the legacy fallback must defer entirely to the journal for an authorized cleanup phase too"
        )
    }

    runSuite("Imported transcription queue record decodes a pre-phase-field journal and recovers it via the legacy fallback") {
        // Fixture: the on-disk shape written by an app version before `phase`
        // and `owner` existed on the journal record. Decoding must still
        // succeed (`phase` defaults to `.queued`), and because the journal
        // alone cannot prove the transcript was already committed, recovery
        // must fall through to the one legacy filesystem check to close the
        // gap rather than silently losing or replaying already-finished work.
        let id = UUID()
        let recordingDate = Date(timeIntervalSince1970: 1_704_067_200)
        let enqueuedAt = recordingDate.addingTimeInterval(5)
        let legacyJSON = """
        {
            "id": "\(id.uuidString)",
            "audioFilename": "imported-legacy.wav",
            "recordingDate": \(recordingDate.timeIntervalSinceReferenceDate),
            "enqueuedAt": \(enqueuedAt.timeIntervalSinceReferenceDate),
            "sttModelRawValue": "parakeet"
        }
        """
        let decoded = try! JSONDecoder().decode(
            ImportedTranscriptionQueueJournalRecord.self,
            from: Data(legacyJSON.utf8)
        )
        assertEqual(decoded.id, id, "a pre-phase-field journal should still decode its job identity")
        assertEqual(
            decoded.phase,
            .queued,
            "a journal predating the phase field must default to queued instead of failing to decode or dropping the record"
        )
        assertNil(decoded.owner, "a pre-owner-field journal should decode with no live lease owner")
        assertEqual(decoded.languageRawValue, "auto", "old journals without a language must retain automatic behavior")

        assertEqual(
            ImportedTranscriptionQueueJournal.recoveryAction(phase: decoded.phase),
            .replayTranscription,
            "the journal alone cannot prove a pre-phase-field record's transcript was already committed"
        )
        assertEqual(
            ImportedTranscriptionQueueJournal.legacyRecoveryAction(phase: decoded.phase, stableTranscriptExists: true),
            .handOffScratch,
            "the legacy filesystem fallback must still recover a pre-phase-field journal whose transcript already exists on disk"
        )
        assertEqual(
            ImportedTranscriptionQueueJournal.legacyRecoveryAction(phase: decoded.phase, stableTranscriptExists: false),
            .replayTranscription,
            "a pre-phase-field journal with no transcript on disk should replay, the same as any unstarted job"
        )
    }

    runSuite("Imported transcription recovery rejects symlinks and non-regular scratch entries") {
        let root = temporaryImportAudioPreparerRoot()
        let scratchURL = root.appendingPathComponent("scratch", isDirectory: true)
        let journalURL = root.appendingPathComponent("state/queue", isDirectory: true)
        let outsideURL = root.appendingPathComponent("outside.wav")
        let symlinkURL = scratchURL.appendingPathComponent("linked.wav")
        let directoryURL = scratchURL.appendingPathComponent("folder.wav", isDirectory: true)
        try! FileManager.default.createDirectory(at: scratchURL, withIntermediateDirectories: true)
        try! Data([0, 1, 2, 3]).write(to: outsideURL)
        try! FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: outsideURL)
        try! FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        assertEqual(
            ImportedTranscriptionQueueJournal.recoveryAudioStatus(
                at: symlinkURL,
                scratchDirectory: scratchURL
            ),
            .unsafeEntry,
            "recovery must not follow a scratch symlink"
        )
        assertEqual(
            ImportedTranscriptionQueueJournal.recoveryAudioStatus(
                at: directoryURL,
                scratchDirectory: scratchURL
            ),
            .unsafeEntry,
            "recovery must not transcribe a non-regular scratch entry"
        )
        assertEqual(
            ImportedTranscriptionQueueJournal.recoveryAudioStatus(
                at: outsideURL,
                scratchDirectory: scratchURL
            ),
            .unsafeEntry,
            "recovery input must remain directly inside app-owned scratch"
        )

        let jobId = UUID()
        let regularURL = scratchURL.appendingPathComponent("regular.wav")
        try! Data([4, 5, 6, 7]).write(to: regularURL)
        try! ImportedTranscriptionQueueJournalFixture.seedUnleasedQueuedRecord(
            id: jobId,
            audioURL: regularURL,
            recordingDate: Date(timeIntervalSince1970: 1_704_067_200),
            sttModelRawValue: "parakeet",
            journalDirectory: journalURL,
            scratchDirectory: scratchURL
        )
        let outsideLockURL = root.appendingPathComponent("outside.lock")
        try! Data().write(to: outsideLockURL)
        try! FileManager.default.createSymbolicLink(
            at: journalURL.appendingPathComponent("import-job-\(jobId.uuidString).lock"),
            withDestinationURL: outsideLockURL
        )
        var rejectedSymlinkLock = false
        do {
            _ = try ImportedTranscriptionQueueJournal.claim(
                id: jobId,
                journalDirectory: journalURL
            )
        } catch {
            rejectedSymlinkLock = true
        }
        assertTrue(rejectedSymlinkLock, "recovery must not follow a symlinked lease file")
    }

    runSuite("Imported queue persistence failure copy only claims durable retry ownership when persisted") {
        assertTrue(
            ImportedAudioQueuePersistenceFailureCopy.displayMessage(preservedForRelaunch: true)
                .contains("saved for retry on the Meetings page"),
            "a persisted failed-queue entry should tell the user where to retry after relaunch"
        )
        let notPreserved = ImportedAudioQueuePersistenceFailureCopy.displayMessage(
            preservedForRelaunch: false
        )
        assertFalse(
            notPreserved.localizedCaseInsensitiveContains("saved"),
            "a failed journal and failed retry entry must not claim that the copied audio is durable"
        )
        assertTrue(
            notPreserved.contains("Import the original file again"),
            "an unrecoverable copied import should give an honest recovery action"
        )
    }

    await runSuite("Every import of the same audio file gets the same content key, and different audio gets a different one") {
        let root = temporaryImportAudioPreparerRoot()
        let scratchURL = root.appendingPathComponent("scratch", isDirectory: true)
        let firstURL = root.appendingPathComponent("Weekly sync.wav")
        let sameBytesURL = root.appendingPathComponent("Weekly sync copy.wav")
        let otherURL = root.appendingPathComponent("Other call.wav")
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let bytes = Data((0..<10_000).map { UInt8($0 % 251) })
        FileManager.default.createFile(atPath: firstURL.path, contents: bytes)
        FileManager.default.createFile(atPath: sameBytesURL.path, contents: bytes)
        FileManager.default.createFile(atPath: otherURL.path, contents: bytes + Data([1]))

        let first = try! await MeetingImportedAudioPreparer.prepareImportedAudio(from: firstURL, scratchDirectory: scratchURL)
        let again = try! await MeetingImportedAudioPreparer.prepareImportedAudio(from: firstURL, scratchDirectory: scratchURL)
        let renamedCopy = try! await MeetingImportedAudioPreparer.prepareImportedAudio(from: sameBytesURL, scratchDirectory: scratchURL)
        let other = try! await MeetingImportedAudioPreparer.prepareImportedAudio(from: otherURL, scratchDirectory: scratchURL)

        assertEqual(first.sourceContentKey?.count, 64, "the content key is a hex SHA-256")
        assertEqual(first.sourceContentKey, again.sourceContentKey, "importing the same file twice gives the same key")
        assertEqual(first.sourceContentKey, renamedCopy.sourceContentKey, "a renamed copy of the same audio gives the same key")
        assertTrue(first.sourceContentKey != other.sourceContentKey, "different audio gives a different key")
        assertEqual(
            first.sourceContentKey,
            try! ImportedAudioContentKey.ofFile(at: firstURL),
            "hashing while copying matches hashing the file on its own (the video path)"
        )
        assertEqual(
            try! ImportedAudioContentKey.ofFile(at: root.appendingPathComponent("missing.wav")),
            nil,
            "an unreadable file gives no key instead of failing the import"
        )
    }

    runSuite("The import journal keeps the source content key across a relaunch, and older journals load without one") {
        let root = temporaryImportAudioPreparerRoot()
        let scratchURL = root.appendingPathComponent("scratch", isDirectory: true)
        let journalURL = root.appendingPathComponent("state/queue", isDirectory: true)
        let audioURL = scratchURL.appendingPathComponent("keyed.wav")
        let id = UUID()
        let key = String(repeating: "ab", count: 32)
        try! FileManager.default.createDirectory(at: scratchURL, withIntermediateDirectories: true)
        try! Data([0, 1, 2, 3]).write(to: audioURL)
        var owner: ImportedTranscriptionQueueJournalSession? = try! ImportedTranscriptionQueueJournal.createClaimed(
            id: id,
            audioURL: audioURL,
            recordingDate: Date(timeIntervalSince1970: 1_704_067_200),
            sttModelRawValue: "parakeet",
            sourceContentKey: key,
            journalDirectory: journalURL,
            scratchDirectory: scratchURL
        )
        assertEqual(owner?.sourceContentKey, key, "the live session carries the key to the naming flow")
        owner = nil
        let recovered = try! ImportedTranscriptionQueueJournal.claim(id: id, journalDirectory: journalURL)
        assertEqual(recovered?.sourceContentKey, key, "a recovered import still dedupes confirmations by its audio")
        try! FileManager.default.removeItem(at: audioURL)
        recovered?.scratchCleanupConfirmed()

        let legacy = """
        {"id":"\(UUID().uuidString)","audioFilename":"old.wav","recordingDate":0,"enqueuedAt":0,"sttModelRawValue":"parakeet"}
        """
        let decoded = try? JSONDecoder().decode(ImportedTranscriptionQueueJournalRecord.self, from: Data(legacy.utf8))
        assertNotNil(decoded, "a journal written before content keys existed still loads")
        assertEqual(decoded?.sourceContentKey, nil, "an older journal has no content key")
    }

    runSuite("Launch finds only unfinished import copies a quit left in scratch") {
        let root = temporaryImportAudioPreparerRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let scratch = root.appendingPathComponent("scratch", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try! FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let written = Date(timeIntervalSince1970: 1_800_000_000)
        func file(_ name: String, in directory: URL? = nil) -> URL {
            let url = (directory ?? scratch).appendingPathComponent(name)
            try! Data([1, 2, 3]).write(to: url)
            try! FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: url.path)
            return url
        }
        let finished = file("imported-finished.m4a")
        _ = file("imported-cut-off.partial.m4a")
        // A finished copy no journal or failed row can be matched to (say the
        // failed queue file didn't decode) is still the only copy: kept.
        _ = file("imported-unreferenced.mp3")
        _ = file("system_audio.partial.wav")
        let elsewhere = file("imported-elsewhere.partial.m4a", in: outside)
        let link = scratch.appendingPathComponent("imported-link.partial.m4a")
        try! FileManager.default.createSymbolicLink(at: link, withDestinationURL: elsewhere)

        assertEqual(
            ImportedTranscriptionQueueJournal.orphanedImportScratchFiles(
                in: scratch, now: written.addingTimeInterval(60 * 60)
            ).map(\.lastPathComponent),
            ["imported-cut-off.partial.m4a"],
            "only the copy that never finished; finished copies, recordings and links stay"
        )
        assertEqual(
            ImportedTranscriptionQueueJournal.orphanedImportScratchFiles(
                in: scratch, now: written.addingTimeInterval(60)
            ),
            [],
            "a copy written moments ago may still be in progress"
        )
        assertTrue(FileManager.default.fileExists(atPath: finished.path))
    }

    await runSuite("A finished import copy never keeps the in-progress name") {
        let root = temporaryImportAudioPreparerRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let scratch = root.appendingPathComponent("scratch", isDirectory: true)
        let source = root.appendingPathComponent("Design review.wav")
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: source.path, contents: Data([0, 1, 2, 3]))

        let prepared = try? await MeetingImportedAudioPreparer.prepareImportedAudio(
            from: source, scratchDirectory: scratch
        )
        assertNotNil(prepared, "the import prepares")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: scratch.path)) ?? []
        assertEqual(names, prepared.map { [$0.copiedAudioURL.lastPathComponent] } ?? [],
                    "scratch holds just the finished copy")
        assertFalse(names.contains { $0.contains(MeetingImportedAudioPreparer.partialFilenameMarker) },
                    "nothing is left under the in-progress name")
        let longAgo = Date(timeIntervalSince1970: 1_800_000_000)
        if let copied = prepared?.copiedAudioURL {
            try? FileManager.default.setAttributes([.modificationDate: longAgo], ofItemAtPath: copied.path)
        }
        assertEqual(
            ImportedTranscriptionQueueJournal.orphanedImportScratchFiles(
                in: scratch, now: longAgo.addingTimeInterval(24 * 60 * 60)
            ),
            [],
            "launch cleanup never takes a finished copy, however old"
        )
    }

    runSuite("An import recovered after a quit keeps the title it was given, and older journals fall back") {
        let root = temporaryImportAudioPreparerRoot()
        let scratchURL = root.appendingPathComponent("scratch", isDirectory: true)
        let journalURL = root.appendingPathComponent("state/queue", isDirectory: true)
        let audioURL = scratchURL.appendingPathComponent("titled.wav")
        defer { try? FileManager.default.removeItem(at: root) }
        try! FileManager.default.createDirectory(at: scratchURL, withIntermediateDirectories: true)
        try! Data([0, 1, 2, 3]).write(to: audioURL)
        var owner: ImportedTranscriptionQueueJournalSession? = try! ImportedTranscriptionQueueJournal.createClaimed(
            id: UUID(),
            audioURL: audioURL,
            recordingDate: Date(timeIntervalSince1970: 1_704_067_200),
            sttModelRawValue: "parakeet",
            suggestedTitle: "Quarterly design review",
            journalDirectory: journalURL,
            scratchDirectory: scratchURL
        )
        assertNotNil(owner, "the import's journal is written")
        owner = nil

        let records = ImportedTranscriptionQueueJournal.load(journalDirectory: journalURL)
        assertEqual(records.map(\.recoveredTitle), ["Quarterly design review"],
                    "after a relaunch the job keeps the file's name, not 'Imported audio'")

        let legacy = """
        {"id":"\(UUID().uuidString)","audioFilename":"old.wav","recordingDate":0,"enqueuedAt":0,"sttModelRawValue":"parakeet"}
        """
        let decoded = try? JSONDecoder().decode(ImportedTranscriptionQueueJournalRecord.self, from: Data(legacy.utf8))
        assertEqual(decoded?.recoveredTitle, "Imported audio", "a journal written before titles were kept uses the generic title")
    }
}

private func importedJournalLeaseProbe(lockURL: URL, expectLocked: Bool) -> Int32 {
    let script = """
    import fcntl, os, sys
    descriptor = os.open(sys.argv[1], os.O_RDWR)
    observed_locked = False
    try:
        fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        observed_locked = True
    expected_locked = sys.argv[2] == "locked"
    os.close(descriptor)
    sys.exit(0 if observed_locked == expected_locked else 92)
    """
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = ["-c", script, lockURL.path, expectLocked ? "locked" : "available"]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    } catch {
        return 90
    }
}

private func assertImportedAudioPreparationError(
    _ expected: MeetingImportedAudioPreparationError,
    sourceURL: URL,
    scratchURL: URL
) async {
    do {
        _ = try await MeetingImportedAudioPreparer.prepareImportedAudio(
            from: sourceURL,
            scratchDirectory: scratchURL
        )
        assertTrue(false, "expected imported-audio preparation to fail")
    } catch let error as MeetingImportedAudioPreparationError {
        assertEqual(error, expected, "import prep should preserve a typed error")
        assertEqual(
            error.diagnosticKind,
            expected.diagnosticKind,
            "typed import errors should expose a stable privacy-safe diagnostic kind"
        )
        assertNotNil(error.errorDescription, "typed import errors should have user-facing copy")
    } catch {
        assertTrue(false, "expected MeetingImportedAudioPreparationError, got \(error)")
    }
}

private func temporaryImportAudioPreparerRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(
        "MeetingImportedAudioPreparerTests-\(UUID().uuidString)",
        isDirectory: true
    )
}

private func importedAudioFilePermissions(of url: URL) -> NSNumber? {
    let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
    return attributes?[.posixPermissions] as? NSNumber
}

private func writeSilentMPEG4AudioFixture(toMovieURL movieURL: URL) throws {
    let fixtureURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/imported-movie-audio-track.mp4.base64")
    let encoded = try String(contentsOf: fixtureURL, encoding: .utf8)
    let compactEncoded = encoded.replacingOccurrences(
        of: "\\s",
        with: "",
        options: .regularExpression
    )
    guard let data = Data(base64Encoded: compactEncoded) else {
        throw NSError(
            domain: "MeetingImportedAudioPreparerTests",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Invalid MPEG-4 audio fixture"]
        )
    }
    try data.write(to: movieURL, options: .atomic)
}
