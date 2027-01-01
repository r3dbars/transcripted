import AVFoundation
import Foundation

func testMeetingAudioStorageManager() async {
    runSuite("Pending publication rejects a reused stem and a migration snapshot") {
        let fm = FileManager.default
        let root = makeMeetingAudioStorageTestDirectory()
        defer { try? fm.removeItem(at: root) }
        do {
            let transcript = try makeTranscript(named: "Meeting", in: root, ageDays: 10)
            _ = makeAudioDirectory(for: transcript)
            let values = try TranscriptFrontmatter.readValues(from: transcript) ?? [:]
            guard let id = TranscriptFrontmatter.captureID(in: values) else { throw CocoaError(.fileReadCorruptFile) }
            let staging = root.appendingPathComponent("private", isDirectory: true)
            let pending = staging.appendingPathComponent(id.uuidString, isDirectory: true)
            try fm.createDirectory(at: pending, withIntermediateDirectories: true)
            let mic = pending.appendingPathComponent("microphone.wav")
            try Data([1]).write(to: mic)
            guard let beforeMove = MeetingAudioStorageManager.PendingTracks(transcript: transcript, root: staging) else {
                throw CocoaError(.fileNoSuchFile)
            }
            MeetingAudioStorageManager.setLibraryMigrationActive(true)
            MeetingAudioStorageManager.setLibraryMigrationActive(false)
            var published = false
            try? beforeMove.commit { published = true }
            assertFalse(published, "a pre-migration export cannot retire private audio")
            guard let beforeRename = MeetingAudioStorageManager.PendingTracks(transcript: transcript, root: staging) else {
                throw CocoaError(.fileNoSuchFile)
            }
            _ = try MeetingArtifactRenamer.rename(transcriptAt: transcript, toStem: "Renamed",
                recoveryStoreDirectory: root.appendingPathComponent("journal"))
            _ = makeAudioDirectory(for: try makeTranscript(named: "Meeting", in: root, ageDays: 1))
            try? beforeRename.commit { published = true }
            assertFalse(published, "new meeting with the same stem must not get the old audio")
            assertTrue(fm.fileExists(atPath: mic.path), "original survives")
            let count = MeetingAudioStorageManager.pruneRetainedAudio(in: root, retentionWindow: .dontKeep, pendingRoot: staging)
            assertEqual(count, 1, "retention finds the renamed meeting by ID")
            assertFalse(fm.fileExists(atPath: pending.path), "private WAV is pruned too")
        } catch { assertTrue(false, "pending publication fixture failed: \(error)") }
    }

    runSuite("Pending audio fixtures refuse the real app folder") {
        let real = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Transcripted", isDirectory: true)
        let realPending = real.appendingPathComponent("tmp/pending-meeting-audio", isDirectory: true)
        for container in [nil, "", "relative/container", "/private/tmp/elsewhere", real.path, "/"] {
            assertTrue((try? isolatedPendingAudioRoot(realPending, container: container)) == nil,
                "container \(container ?? "unset") must not allow a write to the real folder")
        }
        assertTrue((try? isolatedPendingAudioRoot()) != nil, "control: the test container is allowed")
    }

    await runSuite("Private tracks play immediately and recover after failure, quit, rename and library move") {
        let fm = FileManager.default
        let root = makeMeetingAudioStorageTestDirectory()
        defer { try? fm.removeItem(at: root) }
        do {
            let library = root.appendingPathComponent("original", isDirectory: true)
            try fm.createDirectory(at: library, withIntermediateDirectories: true)
            let transcript = try makeTranscript(named: "Meeting", in: library, ageDays: 1)
            let archive = makeAudioDirectory(for: transcript)
            let values = try TranscriptFrontmatter.readValues(from: transcript) ?? [:]
            guard let id = TranscriptFrontmatter.captureID(in: values) else { throw CocoaError(.fileReadCorruptFile) }
            let pending = try isolatedPendingAudioRoot().appendingPathComponent(id.uuidString, isDirectory: true)
            try fm.createDirectory(at: pending, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: pending) }
            let mic = pending.appendingPathComponent("microphone.wav")
            let system = pending.appendingPathComponent("system_audio.wav")
            for url in [mic, system] { try writeFloatWAV(samples: Array(repeating: 0.1, count: 96_000), to: url) }
            let attachment = MeetingAudioArchiveResolver.attachment(forTranscript: transcript)
            assertEqual(attachment?.urls.map { $0.resolvingSymlinksInPath() },
                [system, mic].map { $0.resolvingSymlinksInPath() }, "both tracks play before compression")
            let staging = root.appendingPathComponent("mix", isDirectory: true)
            _ = await MeetingAudioStorageManager.processSavedTranscript(
                at: transcript, retentionWindow: .never,
                converter: ShortenedMeetingAudioConverter(shortSource: mic, shouldFail: true),
                playbackMixStagingDirectory: staging
            )
            assertEqual(try fm.contentsOfDirectory(atPath: archive.path), [], "failed conversion published nothing")
            assertTrue(fm.fileExists(atPath: mic.path) && fm.fileExists(atPath: system.path), "both originals survived")
            let renamed = try MeetingArtifactRenamer.rename(transcriptAt: transcript, toStem: "New title",
                recoveryStoreDirectory: root.appendingPathComponent("journal"))
            let moved = root.appendingPathComponent("moved", isDirectory: true)
            try fm.moveItem(at: library, to: moved)
            let current = moved.appendingPathComponent(renamed.lastPathComponent)
            let target = MeetingArtifactRenamer.audioDirectoryURL(for: current)
            // Quit after one publication, partway through the second encode.
            try await AVFoundationMeetingAudioConverter().convertWAVToM4A(
                sourceURL: mic, destinationURL: target.appendingPathComponent("microphone.m4a"))
            let interrupted = pending.appendingPathComponent(".system_audio-\(UUID()).m4a")
            try Data([0]).write(to: interrupted)
            try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-7 * 3600)], ofItemAtPath: interrupted.path)
            _ = await MeetingAudioStorageManager.processExistingRetainedAudio(
                in: moved, retentionWindow: .never, playbackMixStagingDirectory: staging)
            assertEqual(try fm.contentsOfDirectory(atPath: target.path).sorted(),
                ["microphone.m4a", "playback.m4a", "system_audio.m4a"], "launch recovered all audio")
            assertFalse(fm.fileExists(atPath: pending.path), "private copies retired after validation")
            assertEqual(MeetingAudioArchiveResolver.attachment(forTranscript: current)?.urls.first?.lastPathComponent,
                "playback.m4a", "playback uses the completed mix")
            for name in try fm.contentsOfDirectory(atPath: target.path) {
                assertEqual(try fm.attributesOfItem(atPath: target.appendingPathComponent(name).path)[.posixPermissions] as? Int,
                    0o600, "only the owner can read retained audio")
            }
        } catch { assertTrue(false, "private recovery fixture failed: \(error)") }
    }

    await runSuite("Private tracks survive a sync app or library move dropping the empty archive folder") {
        let fm = FileManager.default
        let root = makeMeetingAudioStorageTestDirectory()
        defer { try? fm.removeItem(at: root) }
        do {
            let transcript = try makeTranscript(named: "Meeting", in: root, ageDays: 1)
            let archive = MeetingArtifactRenamer.audioDirectoryURL(for: transcript)
            // A sync app's copy has the same ID and must not take the audio.
            let conflict = root.appendingPathComponent("Meeting (conflicted copy).md")
            try fm.copyItem(at: transcript, to: conflict)
            let values = try TranscriptFrontmatter.readValues(from: transcript) ?? [:]
            guard let id = TranscriptFrontmatter.captureID(in: values) else { throw CocoaError(.fileReadCorruptFile) }
            let pending = try isolatedPendingAudioRoot().appendingPathComponent(id.uuidString, isDirectory: true)
            try fm.createDirectory(at: pending, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: pending) }
            let mic = pending.appendingPathComponent("microphone.wav")
            let system = pending.appendingPathComponent("system_audio.wav")
            for url in [mic, system] { try writeFloatWAV(samples: Array(repeating: 0.1, count: 96_000), to: url) }
            assertFalse(fm.fileExists(atPath: archive.deletingLastPathComponent().path), "control: the whole audio folder is gone")
            assertEqual(MeetingAudioArchiveResolver.attachment(forTranscript: transcript)?.urls.count, 2,
                "both tracks still play without the folder")
            let staging = root.appendingPathComponent("mix", isDirectory: true)
            _ = await MeetingAudioStorageManager.processExistingRetainedAudio(
                in: root, retentionWindow: .never, playbackMixStagingDirectory: staging)
            assertEqual(try fm.contentsOfDirectory(atPath: archive.path).sorted(),
                ["microphone.m4a", "playback.m4a", "system_audio.m4a"], "launch puts the folder back and finishes conversion")
            assertFalse(fm.fileExists(atPath: pending.path), "private copies retired after validation")
            assertFalse(fm.fileExists(atPath: MeetingArtifactRenamer.audioDirectoryURL(for: conflict).path),
                "the conflicted copy gets no folder")
        } catch { assertTrue(false, "missing archive fixture failed: \(error)") }
    }

    runSuite("Retention still deletes private tracks when their archive folder is missing") {
        let fm = FileManager.default
        do {
            for (window, age, starred, deletes) in [
                (AudioRetentionWindow.dontKeep, 10, false, true), (.dontKeep, 10, true, false),
                (.sevenDays, 10, false, true), (.sevenDays, 1, false, false), (.never, 10, false, false)
            ] as [(AudioRetentionWindow, Int, Bool, Bool)] {
                let root = makeMeetingAudioStorageTestDirectory()
                defer { try? fm.removeItem(at: root) }
                let transcript = try makeTranscript(named: "Meeting", in: root, ageDays: age)
                if starred {
                    let text = try String(contentsOf: transcript, encoding: .utf8)
                    try text.replacingOccurrences(of: "capture_type: meeting", with: "capture_type: meeting\nstarred: true")
                        .write(to: transcript, atomically: true, encoding: .utf8)
                }
                let values = try TranscriptFrontmatter.readValues(from: transcript) ?? [:]
                assertEqual(MeetingStarFrontmatter.isStarred(values: values), starred, "control: star is read back")
                guard let id = TranscriptFrontmatter.captureID(in: values) else { throw CocoaError(.fileReadCorruptFile) }
                let staging = root.appendingPathComponent("private", isDirectory: true)
                let pending = staging.appendingPathComponent(id.uuidString, isDirectory: true)
                let unrelated = staging.appendingPathComponent(UUID().uuidString, isDirectory: true)
                for folder in [pending, unrelated] {
                    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                    try Data([1]).write(to: folder.appendingPathComponent("microphone.wav"))
                }
                // What a quit in the middle of the private copy leaves behind.
                try Data([1]).write(to: pending.appendingPathComponent(".system_audio-\(UUID().uuidString).wav"))
                let count = MeetingAudioStorageManager.pruneRetainedAudio(in: root, retentionWindow: window, pendingRoot: staging)
                assertEqual(count, deletes ? 1 : 0, "\(window), \(age) days, starred \(starred)")
                assertEqual(fm.fileExists(atPath: pending.path), !deletes, "private WAV follows the retention setting")
                assertTrue(fm.fileExists(atPath: unrelated.path), "another meeting's audio is left alone")
                assertTrue(fm.fileExists(atPath: transcript.path), "retention never removes the transcript")
            }
        } catch { assertTrue(false, "missing archive retention fixture failed: \(error)") }
    }

    await runSuite("A missing archive folder is never restored through a symlink") {
        let fm = FileManager.default
        let root = makeMeetingAudioStorageTestDirectory()
        let outside = makeMeetingAudioStorageTestDirectory()
        defer {
            try? fm.removeItem(at: root)
            try? fm.removeItem(at: outside)
        }
        do {
            let transcript = try makeTranscript(named: "Meeting", in: root, ageDays: 10)
            let values = try TranscriptFrontmatter.readValues(from: transcript) ?? [:]
            guard let id = TranscriptFrontmatter.captureID(in: values) else { throw CocoaError(.fileReadCorruptFile) }
            let staging = root.appendingPathComponent("private", isDirectory: true)
            let pending = staging.appendingPathComponent(id.uuidString, isDirectory: true)
            try fm.createDirectory(at: pending, withIntermediateDirectories: true)
            try Data([1]).write(to: pending.appendingPathComponent("microphone.wav"))
            try fm.createSymbolicLink(at: root.appendingPathComponent("audio"), withDestinationURL: outside)
            _ = await MeetingAudioStorageManager.processSavedTranscript(at: transcript, retentionWindow: .never, pendingRoot: staging,
                playbackMixStagingDirectory: staging.appendingPathComponent("mix", isDirectory: true))
            assertEqual(try fm.contentsOfDirectory(atPath: outside.path), [], "nothing is written outside the library")
            // Someone else's folder can hold a file that looks like our M4A.
            let mic = pending.appendingPathComponent("microphone.wav")
            try writeFloatWAV(samples: Array(repeating: 0.1, count: 96_000), to: mic)
            let lookalike = outside.appendingPathComponent("Meeting_audio/microphone.m4a")
            try fm.createDirectory(at: lookalike.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await AVFoundationMeetingAudioConverter().convertWAVToM4A(sourceURL: mic, destinationURL: lookalike)
            _ = await MeetingAudioStorageManager.processSavedTranscript(at: transcript, retentionWindow: .never, pendingRoot: staging,
                playbackMixStagingDirectory: staging.appendingPathComponent("mix", isDirectory: true))
            assertTrue(fm.fileExists(atPath: mic.path), "a lookalike behind a link can't retire the private WAV")
            _ = MeetingAudioStorageManager.pruneRetainedAudio(in: root, retentionWindow: .dontKeep, pendingRoot: staging)
            assertTrue(fm.fileExists(atPath: lookalike.path), "retention doesn't follow the link either")
            assertFalse(fm.fileExists(atPath: pending.path), "the private WAV still follows the setting")
        } catch { assertTrue(false, "symlinked audio folder fixture failed: \(error)") }
    }

    runSuite("A conflicted copy cannot take or delete a starred meeting's private audio") {
        let fm = FileManager.default
        do {
            for (starOriginal, starCopy, deletes) in [(true, false, false), (false, true, false), (false, false, true)] {
                let root = makeMeetingAudioStorageTestDirectory()
                defer { try? fm.removeItem(at: root) }
                let original = try makeTranscript(named: "Meeting", in: root, ageDays: 10)
                let copy = root.appendingPathComponent("Meeting (conflicted copy).md")
                let text = try String(contentsOf: original, encoding: .utf8)
                let starred = text.replacingOccurrences(of: "capture_type: meeting", with: "capture_type: meeting\nstarred: true")
                try (starOriginal ? starred : text).write(to: original, atomically: true, encoding: .utf8)
                try (starCopy ? starred : text).write(to: copy, atomically: true, encoding: .utf8)
                _ = makeAudioDirectory(for: copy) // only the copy kept its folder
                let values = try TranscriptFrontmatter.readValues(from: original) ?? [:]
                guard let id = TranscriptFrontmatter.captureID(in: values) else { throw CocoaError(.fileReadCorruptFile) }
                let staging = root.appendingPathComponent("private", isDirectory: true)
                let pending = staging.appendingPathComponent(id.uuidString, isDirectory: true)
                try fm.createDirectory(at: pending, withIntermediateDirectories: true)
                try Data([1]).write(to: pending.appendingPathComponent("microphone.wav"))
                let owner = MeetingAudioStorageManager.pendingOwners(in: root, pendingRoot: staging, fileManager: fm)[id]
                assertEqual(owner?.transcript.lastPathComponent, "Meeting.md", "the original owns the audio")
                assertEqual(MeetingAudioStorageManager.transcriptsByCaptureID(in: root, fileManager: fm)?.byID[id]?.count, 2,
                    "control: both transcripts share the ID")
                _ = MeetingAudioStorageManager.pruneRetainedAudio(in: root, retentionWindow: .dontKeep, pendingRoot: staging)
                assertEqual(fm.fileExists(atPath: pending.path), !deletes,
                    "stars: original \(starOriginal), copy \(starCopy)")
            }
        } catch { assertTrue(false, "conflicted copy fixture failed: \(error)") }
    }

    await runSuite("A library that was copied elsewhere can't take or delete private audio") {
        let fm = FileManager.default
        let old = makeMeetingAudioStorageTestDirectory()
        let staging = makeMeetingAudioStorageTestDirectory()
        defer {
            try? fm.removeItem(at: old)
            try? fm.removeItem(at: staging)
        }
        do {
            // A retired library is compared with the current one, so stop here
            // unless that is the test container's.
            _ = try isolatedPendingAudioRoot()
            let meetings = old.appendingPathComponent("meetings", isDirectory: true)
            try fm.createDirectory(at: meetings, withIntermediateDirectories: true)
            let transcript = try makeTranscript(named: "Meeting", in: meetings, ageDays: 10)
            let archive = makeAudioDirectory(for: transcript)
            let values = try TranscriptFrontmatter.readValues(from: transcript) ?? [:]
            guard let id = TranscriptFrontmatter.captureID(in: values) else { throw CocoaError(.fileReadCorruptFile) }
            let mic = staging.appendingPathComponent("\(id.uuidString)/microphone.wav")
            try fm.createDirectory(at: mic.deletingLastPathComponent(), withIntermediateDirectories: true)
            try writeFloatWAV(samples: Array(repeating: 0.1, count: 96_000), to: mic)

            MeetingAudioStorageManager.setLibraryMigrationActive(true)
            _ = MeetingAudioStorageManager.pruneRetainedAudio(in: meetings, retentionWindow: .dontKeep, pendingRoot: staging)
            assertTrue(fm.fileExists(atPath: mic.path), "nothing private is deleted while the library is copied")
            MeetingAudioStorageManager.setLibraryMigrationActive(false, retiring: old)

            // A pass that began before the switch only reaches this meeting now.
            _ = MeetingAudioStorageManager.pruneRetainedAudio(in: meetings, retentionWindow: .dontKeep, pendingRoot: staging)
            let converted = await MeetingAudioStorageManager.compressWAVAudio(
                in: archive, pending: MeetingAudioStorageManager.PendingTracks(transcript: transcript, root: staging))
            assertEqual(converted, 0, "the old library can't finish the conversion")
            assertTrue(fm.fileExists(atPath: mic.path), "the private WAV waits for the new library")

            let new = makeMeetingAudioStorageTestDirectory()
            defer { try? fm.removeItem(at: new) }
            let moved = new.appendingPathComponent("Meeting.md")
            try fm.copyItem(at: transcript, to: moved)
            _ = await MeetingAudioStorageManager.processExistingRetainedAudio(
                in: new, retentionWindow: .never, pendingRoot: staging,
                playbackMixStagingDirectory: staging.appendingPathComponent("mix", isDirectory: true))
            assertTrue(fm.fileExists(atPath: MeetingArtifactRenamer.audioDirectoryURL(for: moved)
                .appendingPathComponent("microphone.m4a").path), "the new library gets the audio")
            assertFalse(fm.fileExists(atPath: mic.path), "and only then is the private WAV retired")
        } catch { assertTrue(false, "retired library fixture failed: \(error)") }
    }

    await runSuite("A conflicted copy's star and its own transcription leave the original's audio alone") {
        let fm = FileManager.default
        let root = makeMeetingAudioStorageTestDirectory()
        defer { try? fm.removeItem(at: root) }
        do {
            let original = try makeTranscript(named: "Meeting", in: root, ageDays: 10)
            let copy = root.appendingPathComponent("Meeting (conflicted copy).md")
            let text = try String(contentsOf: original, encoding: .utf8)
            try text.replacingOccurrences(of: "capture_type: meeting", with: "capture_type: meeting\nstarred: true")
                .write(to: copy, atomically: true, encoding: .utf8)
            let values = try TranscriptFrontmatter.readValues(from: original) ?? [:]
            guard let id = TranscriptFrontmatter.captureID(in: values) else { throw CocoaError(.fileReadCorruptFile) }
            let staging = root.appendingPathComponent("private", isDirectory: true)
            let mic = staging.appendingPathComponent("\(id.uuidString)/microphone.wav")
            try fm.createDirectory(at: mic.deletingLastPathComponent(), withIntermediateDirectories: true)
            try writeFloatWAV(samples: Array(repeating: 0.1, count: 96_000), to: mic)

            _ = await MeetingAudioStorageManager.processSavedTranscript(
                at: copy, retentionWindow: .never, pendingRoot: staging,
                playbackMixStagingDirectory: staging.appendingPathComponent("mix", isDirectory: true))
            assertTrue(fm.fileExists(atPath: mic.path), "saving over the copy doesn't take the original's audio")
            assertFalse(fm.fileExists(atPath: MeetingArtifactRenamer.audioDirectoryURL(for: copy).path),
                "or publish it under the copy's name")

            let converted = MeetingArtifactRenamer.audioDirectoryURL(for: original).appendingPathComponent("microphone.m4a")
            for pass in 1...2 {
                _ = await MeetingAudioStorageManager.processExistingRetainedAudio(
                    in: root, retentionWindow: .dontKeep, pendingRoot: staging,
                playbackMixStagingDirectory: staging.appendingPathComponent("mix", isDirectory: true))
                assertTrue(fm.fileExists(atPath: converted.path), "pass \(pass): the star still protects the converted audio")
            }
            assertFalse(fm.fileExists(atPath: mic.path), "control: the private copy was retired")
            try text.write(to: copy, atomically: true, encoding: .utf8)
            _ = MeetingAudioStorageManager.pruneRetainedAudio(in: root, retentionWindow: .dontKeep, pendingRoot: staging)
            assertFalse(fm.fileExists(atPath: converted.path), "without a star the setting applies again")
        } catch { assertTrue(false, "starred copy fixture failed: \(error)") }
    }

    runSuite("A transcript renamed while the library is listed gives no list, not a partial one") {
        let root = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            _ = try makeTranscript(named: "Meeting", in: root, ageDays: 10)
            let copy = try makeTranscript(named: "Copy", in: root, ageDays: 10)
            try FileManager.default.createSymbolicLink(
                at: root.appendingPathComponent("broken.md"), withDestinationURL: root.appendingPathComponent("gone.md"))
            let fm = RenameAfterListing(copy)
            assertTrue(MeetingAudioStorageManager.transcriptsByCaptureID(in: root, fileManager: fm) == nil,
                "a star on the renamed one could be missed")
            assertEqual(MeetingAudioStorageManager.transcriptsByCaptureID(in: root, fileManager: fm)?.byID.count, 2,
                "the next pass sees both, whatever a broken link points at")
        } catch { assertTrue(false, "renamed transcript fixture failed: \(error)") }
    }

    runSuite("Sync app copies are recognized by name, with or without the original") {
        func related(_ first: String, _ second: String) -> Bool {
            MeetingStoragePaths.mayBeCopies(URL(fileURLWithPath: "/\(first).md"), URL(fileURLWithPath: "/\(second).md"))
        }
        assertTrue(related("Meeting", "Meeting (Mac conflicted copy)"), "original and copy")
        assertTrue(related("Meeting", "Meeting 2"), "numbered copy")
        assertTrue(related("Meeting (Mac conflicted copy)", "Meeting (Laptop conflicted copy)"), "two copies")
        assertTrue(related("Meeting.sync-conflict-20261229-AB", "Meeting.sync-conflict-20261228-CD"), "two dated copies")
        assertTrue(related("Meeting 2", "Meeting 3"), "two numbered copies")
        assertFalse(related("2026-12-29 Standup", "2026-12-29 Planning"), "same day, different meetings")
    }

    runSuite("An unreadable copy holds up its own meeting's cleanup, not the library's") {
        let fm = FileManager.default
        let root = makeMeetingAudioStorageTestDirectory()
        defer { try? fm.removeItem(at: root) }
        do {
            let staging = root.appendingPathComponent("private", isDirectory: true)
            var pending: [URL] = []
            for name in ["Meeting", "Other"] {
                let transcript = try makeTranscript(named: name, in: root, ageDays: 10)
                let values = try TranscriptFrontmatter.readValues(from: transcript) ?? [:]
                guard let id = TranscriptFrontmatter.captureID(in: values) else { throw CocoaError(.fileReadCorruptFile) }
                let folder = staging.appendingPathComponent(id.uuidString, isDirectory: true)
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data([1]).write(to: folder.appendingPathComponent("microphone.wav"))
                pending.append(folder)
            }
            let copy = root.appendingPathComponent("Meeting (conflicted copy).md")
            try fm.copyItem(at: root.appendingPathComponent("Meeting.md"), to: copy)
            try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: copy.path)
            _ = MeetingAudioStorageManager.pruneRetainedAudio(in: root, retentionWindow: .dontKeep, pendingRoot: staging)
            assertTrue(fm.fileExists(atPath: pending[0].path), "the unreadable copy may be starred")
            assertFalse(fm.fileExists(atPath: pending[1].path), "other meetings still follow the setting")
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
            _ = MeetingAudioStorageManager.pruneRetainedAudio(in: root, retentionWindow: .dontKeep, pendingRoot: staging)
            assertFalse(fm.fileExists(atPath: pending[0].path), "once it reads as unstarred, the setting applies")
        } catch { assertTrue(false, "unreadable copy fixture failed: \(error)") }
    }

    await runSuite("Copying a library finishes its private audio first, so both copies have it") {
        let fm = FileManager.default
        do {
            for converts in [true, false] {
                let root = makeMeetingAudioStorageTestDirectory()
                defer { try? fm.removeItem(at: root) }
                let old = root.appendingPathComponent("old", isDirectory: true)
                let new = root.appendingPathComponent("new", isDirectory: true)
                let meetings = old.appendingPathComponent("meetings", isDirectory: true)
                try fm.createDirectory(at: meetings, withIntermediateDirectories: true)
                let transcript = try makeTranscript(named: "Meeting", in: meetings, ageDays: 10)
                let values = try TranscriptFrontmatter.readValues(from: transcript) ?? [:]
                guard let id = TranscriptFrontmatter.captureID(in: values) else { throw CocoaError(.fileReadCorruptFile) }
                let staging = root.appendingPathComponent("private", isDirectory: true)
                let mic = staging.appendingPathComponent("\(id.uuidString)/microphone.wav")
                try fm.createDirectory(at: mic.deletingLastPathComponent(), withIntermediateDirectories: true)
                try writeFloatWAV(samples: Array(repeating: 0.1, count: 96_000), to: mic)
                let converter: MeetingAudioFileConverting = converts
                    ? AVFoundationMeetingAudioConverter() : ShortenedMeetingAudioConverter(shortSource: mic, shouldFail: true)
                let unfinished = await MeetingAudioStorageManager.beginLibraryCopy(
                    from: meetings, pendingRoot: staging, converter: converter,
                    playbackMixStagingDirectory: root.appendingPathComponent("mix", isDirectory: true))
                let planner = CaptureLibraryMigrationPlanner()
                _ = try planner.copy(planner.makePlan(from: old, to: new))
                MeetingAudioStorageManager.setLibraryMigrationActive(false, retiring: old)
                assertEqual(unfinished, converts ? 0 : 1, "says when a recording couldn't be finished")
                for library in [old, new] {
                    assertEqual(fm.fileExists(atPath: library.appendingPathComponent("meetings/audio/Meeting_audio/microphone.m4a").path),
                        converts, "converts \(converts): \(library.lastPathComponent) library")
                }
                assertEqual(fm.fileExists(atPath: mic.path), !converts, "an unfinished recording stays private")
            }
        } catch { assertTrue(false, "library copy fixture failed: \(error)") }
    }

    await runSuite("A library copy counts a meeting that waits on an unreadable copy") {
        let fm = FileManager.default
        let root = makeMeetingAudioStorageTestDirectory()
        let staging = makeMeetingAudioStorageTestDirectory()
        let copy = root.appendingPathComponent("Meeting 2.md")
        defer {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
            try? fm.removeItem(at: root)
            try? fm.removeItem(at: staging)
        }
        do {
            let transcript = try makeTranscript(named: "Meeting", in: root, ageDays: 10)
            let values = try TranscriptFrontmatter.readValues(from: transcript) ?? [:]
            guard let id = TranscriptFrontmatter.captureID(in: values) else { throw CocoaError(.fileReadCorruptFile) }
            try fm.copyItem(at: transcript, to: copy)
            try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: copy.path)
            let mic = staging.appendingPathComponent("\(id.uuidString)/microphone.wav")
            try fm.createDirectory(at: mic.deletingLastPathComponent(), withIntermediateDirectories: true)
            try writeFloatWAV(samples: Array(repeating: 0.1, count: 96_000), to: mic)
            let unfinished = await MeetingAudioStorageManager.beginLibraryCopy(
                from: root, pendingRoot: staging,
                playbackMixStagingDirectory: root.appendingPathComponent("mix", isDirectory: true))
            MeetingAudioStorageManager.setLibraryMigrationActive(false)
            assertEqual(unfinished, 1, "the waiting meeting is reported")
            assertTrue(fm.fileExists(atPath: mic.path), "its audio stays private")
        } catch { assertTrue(false, "unreadable copy fixture failed: \(error)") }
    }

    await runSuite("Transcribe again and playback follow a track that converts after Home scanned it") {
        let fm = FileManager.default
        let root = makeMeetingAudioStorageTestDirectory()
        defer { try? fm.removeItem(at: root) }
        do {
            let transcript = try makeTranscript(named: "Meeting", in: root, ageDays: 1)
            let archive = makeAudioDirectory(for: transcript)
            let values = try TranscriptFrontmatter.readValues(from: transcript) ?? [:]
            guard let id = TranscriptFrontmatter.captureID(in: values) else { throw CocoaError(.fileReadCorruptFile) }
            let pending = try isolatedPendingAudioRoot().appendingPathComponent(id.uuidString, isDirectory: true)
            try fm.createDirectory(at: pending, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: pending) }
            let mic = pending.appendingPathComponent("microphone.wav")
            let system = pending.appendingPathComponent("system_audio.wav")
            for url in [mic, system] { try writeFloatWAV(samples: Array(repeating: 0.1, count: 96_000), to: url) }
            guard let scanned = MeetingAudioArchiveResolver.attachment(forTranscript: transcript)?.retranscriptionInput else {
                throw CocoaError(.fileNoSuchFile)
            }
            let promoted = archive.appendingPathComponent("microphone.m4a")
            try await AVFoundationMeetingAudioConverter().convertWAVToM4A(sourceURL: mic, destinationURL: promoted)
            try fm.removeItem(at: mic)
            let current = MeetingAudioArchiveResolver.currentRetranscriptionInput(forTranscript: transcript, scanned: scanned)
            assertEqual(current?.micURL?.lastPathComponent, "microphone.m4a", "the converted mic is found in the library")
            assertEqual(current?.systemURL.lastPathComponent, "system_audio.wav", "the other track is still private")
            let file = MeetingAudioPlaybackLoadingPolicy.openRetainedFile(for: mic, archive: archive) { try AVAudioFile(forReading: $0) }
            assertEqual(file?.url.lastPathComponent, "microphone.m4a", "playback opens the converted track")
            // A conflicted copy shares the private track, but not the mic that
            // moved to the original's folder.
            let copy = root.appendingPathComponent("Meeting 2.md")
            try fm.copyItem(at: transcript, to: copy)
            guard let half = MeetingAudioArchiveResolver.attachment(forTranscript: copy)?.retranscriptionInput else {
                throw CocoaError(.fileNoSuchFile)
            }
            assertTrue(MeetingAudioArchiveResolver.currentRetranscriptionInput(forTranscript: copy, scanned: half) == nil,
                "a freshly scanned copy can't be transcribed again from one side")
            let imported = pending.appendingPathComponent("recording.wav")
            try fm.copyItem(at: system, to: imported)
            let importInput = MeetingRetranscriptionInput(micURL: nil, systemURL: imported)
            assertEqual(MeetingAudioArchiveResolver.currentRetranscriptionInput(forTranscript: copy, scanned: importInput)?
                .systemURL.lastPathComponent, "recording.wav", "an import holds every voice in one private file")
            try fm.removeItem(at: imported)
            let copyArchive = makeAudioDirectory(for: copy)
            try fm.copyItem(at: system, to: copyArchive.appendingPathComponent("system_audio.wav"))
            try fm.removeItem(at: system)
            assertTrue(MeetingAudioArchiveResolver.currentRetranscriptionInput(forTranscript: copy, scanned: half) == nil,
                "nor once that side reached its own folder")
            // The saved v2 format keeps no utterance counts, only the rows.
            for (row, allowed) in [("[00:00] **You:** Hello.", false), ("[00:00] **System/Speaker 1:** Hello.", true)] {
                try """
                ---
                capture_id: "\(id.uuidString)"
                capture_type: meeting
                format_version: 2
                ---

                ## Transcript

                \(row)
                """.write(to: copy, atomically: true, encoding: .utf8)
                assertEqual(MeetingAudioArchiveResolver.currentRetranscriptionInput(forTranscript: copy, scanned: half) != nil, allowed,
                    "only a meeting without this person's words can use system audio alone: \(row)")
            }
            try fm.removeItem(at: promoted)
            assertTrue(MeetingAudioArchiveResolver.currentRetranscriptionInput(forTranscript: transcript, scanned: scanned) == nil,
                "a missing mic stops the request instead of dropping that side")
        } catch { assertTrue(false, "converted track fixture failed: \(error)") }
    }

    await runSuite("Failed meetings compress in private storage and never enter the library") {
        let fm = FileManager.default
        let root = makeMeetingAudioStorageTestDirectory()
        defer { try? fm.removeItem(at: root) }
        do {
            let staging = root.appendingPathComponent("pending", isDirectory: true)
            let library = root.appendingPathComponent("library", isDirectory: true)
            let source = makeFailedMeetingAudioDirectory(in: staging).appendingPathComponent("microphone.wav")
            let system = source.deletingLastPathComponent().appendingPathComponent("system_audio.wav")
            for url in [source, system] { try writeFloatWAV(samples: Array(repeating: 0.1, count: 96_000), to: url) }
            let pair = FailedMeetingAudioCompressionCandidate(id: UUID(), micAudioURL: source, systemAudioURL: system)
            for commit in [false, true] {
                let result = await MeetingAudioStorageManager.compressFailedTranscriptionAudio(
                    candidates: [pair], audioArchiveRoot: library, pendingRoot: staging
                ) { update in
                    assertTrue(fm.fileExists(atPath: source.path), "source survives until commit")
                    assertEqual(update.micAudioURL, source.deletingPathExtension().appendingPathExtension("m4a"), "beside the source")
                    return commit
                }
                assertEqual(result.updatedEntries, commit ? 1 : 0, "queue commit controls retirement")
                assertEqual(try fm.contentsOfDirectory(atPath: source.deletingLastPathComponent().path).sorted(),
                    commit ? ["microphone.m4a", "system_audio.m4a"] : ["microphone.wav", "system_audio.wav"], "commit \(commit)")
            }
            assertFalse(fm.fileExists(atPath: library.path), "the library isn't touched")
        } catch { assertTrue(false, "failed queue fixture failed: \(error)") }
    }

    await runSuite("MeetingAudioStorageManager retains WAV when a decodable M4A is shortened") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let shortWAV = directory.appendingPathComponent("short.wav")
            try writeFloatWAV(samples: Array(repeating: 0.1, count: 24_000), to: shortWAV)
            for preexisting in [false, true] {
                let transcript = try makeTranscript(named: "Truncated-\(preexisting)", in: directory, ageDays: 1)
                let archive = makeAudioDirectory(for: transcript)
                let source = archive.appendingPathComponent("microphone.wav")
                let destination = archive.appendingPathComponent("microphone.m4a")
                try writeFloatWAV(samples: Array(repeating: 0.1, count: 96_000), to: source)
                if preexisting {
                    try await AVFoundationMeetingAudioConverter().convertWAVToM4A(sourceURL: shortWAV, destinationURL: destination)
                    assertTrue(AVFoundationMeetingAudioValidator().isUsableAudioFile(at: destination, fileManager: .default),
                        "control: shortened export is valid decodable audio")
                }
                let converted = await MeetingAudioStorageManager.compressWAVAudio(
                    in: archive,
                    converter: ShortenedMeetingAudioConverter(shortSource: shortWAV, shouldFail: preexisting)
                )
                assertEqual(converted, 0, "shortened conversion cannot count as a durable replacement")
                assertTrue(FileManager.default.fileExists(atPath: source.path), "keep original WAV for both newly converted and preexisting partial M4A")
            }
        } catch { assertTrue(false, "real codec fixture setup failed: \(error)") }
    }

    await runSuite("MeetingAudioStorageManager accepts a complete real AAC conversion") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let transcript = try makeTranscript(named: "Complete", in: directory, ageDays: 1)
            let archive = makeAudioDirectory(for: transcript)
            let source = archive.appendingPathComponent("microphone.wav")
            try writeFloatWAV(samples: Array(repeating: 0.1, count: 96_000), to: source)
            let external = directory.appendingPathComponent("external.m4a")
            try await AVFoundationMeetingAudioConverter().convertWAVToM4A(sourceURL: source, destinationURL: external)
            let linked = directory.appendingPathComponent("linked.m4a")
            try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: external)
            assertFalse(AVFoundationMeetingAudioValidator().isCompleteReplacement(at: linked, for: source, fileManager: .default),
                "a symlink to external audio must not authorize source deletion")
            let converted = await MeetingAudioStorageManager.compressWAVAudio(in: archive)
            assertEqual(converted, 1, "codec padding must not prevent normal compression")
            assertFalse(FileManager.default.fileExists(atPath: source.path), "delete source only after complete replacement verification")
            assertTrue(FileManager.default.fileExists(atPath: archive.appendingPathComponent("microphone.m4a").path), "retain compressed audio")
        } catch { assertTrue(false, "real codec fixture setup failed: \(error)") }
    }

    await runSuite("MeetingAudioStorageManager builds the playback mix outside the capture library") {
        let directory = makeMeetingAudioStorageTestDirectory()
        let staging = makeMeetingAudioStorageTestDirectory().appendingPathComponent("staging", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: staging.deletingLastPathComponent())
        }
        do {
            let transcript = try makeTranscript(named: "Synced", in: directory, ageDays: 1)
            let archive = makeAudioDirectory(for: transcript)
            try writeFloatWAV(samples: Array(repeating: 0.1, count: 96_000), to: archive.appendingPathComponent("microphone.wav"))
            try writeFloatWAV(samples: Array(repeating: 0.2, count: 96_000), to: archive.appendingPathComponent("system_audio.wav"))
            let mixer = RecordingPlaybackMixer()
            let created = await MeetingAudioStorageManager.createPlaybackMixIfNeeded(
                in: archive, playbackMixer: mixer, stagingDirectory: staging
            )
            assertTrue(created, "the mix should be created")
            assertEqual(mixer.destinations.map { $0.deletingLastPathComponent().standardizedFileURL.path },
                [staging.standardizedFileURL.path], "the uncompressed mix is written to staging, never the library")
            assertTrue(FileManager.default.fileExists(atPath: archive.appendingPathComponent("playback.m4a").path),
                "the finished M4A lands next to the meeting")
            assertFalse(FileManager.default.fileExists(atPath: archive.appendingPathComponent("playback.wav").path),
                "no uncompressed mix in the library")
            assertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), [], "staging is left empty")
        } catch { assertTrue(false, "playback staging fixture failed: \(error)") }
    }

    await runSuite("MeetingAudioStorageManager keeps the WAV mix out of the library when compression fails") {
        let directory = makeMeetingAudioStorageTestDirectory()
        let staging = makeMeetingAudioStorageTestDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: staging)
        }
        do {
            let transcript = try makeTranscript(named: "Fallback", in: directory, ageDays: 1)
            let archive = makeAudioDirectory(for: transcript)
            let mic = archive.appendingPathComponent("microphone.wav")
            try writeFloatWAV(samples: Array(repeating: 0.1, count: 96_000), to: mic)
            try writeFloatWAV(samples: Array(repeating: 0.2, count: 96_000), to: archive.appendingPathComponent("system_audio.wav"))
            // A crash mid-mix can leave a WAV behind; another mix may still be running.
            let crashed = staging.appendingPathComponent(".playback-\(UUID().uuidString).wav")
            let running = staging.appendingPathComponent(".playback-\(UUID().uuidString).wav")
            try Data("crashed".utf8).write(to: crashed)
            try Data("running".utf8).write(to: running)
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-7 * 60 * 60)], ofItemAtPath: crashed.path
            )
            let mixer = RecordingPlaybackMixer()
            let created = await MeetingAudioStorageManager.createPlaybackMixIfNeeded(
                in: archive,
                converter: ShortenedMeetingAudioConverter(shortSource: mic, shouldFail: true),
                playbackMixer: mixer,
                stagingDirectory: staging
            )
            assertFalse(created, "no mix reached the library yet")
            assertEqual(try FileManager.default.contentsOfDirectory(atPath: archive.path).sorted(),
                ["microphone.wav", "system_audio.wav"], "no playback.wav and no hidden leftovers in the library")
            let kept = try FileManager.default.contentsOfDirectory(atPath: staging.path).sorted()
            assertEqual(kept.filter { $0.hasPrefix(".playback-kept-") }.count, 1, "the WAV mix waits in staging")
            assertTrue(kept.contains(running.lastPathComponent), "a running mix is left alone")
            assertFalse(kept.contains(crashed.lastPathComponent), "a crashed mix is cleaned up after six hours")

            // Compression works on the next pass: the kept mix becomes playback.m4a.
            let retried = await MeetingAudioStorageManager.createPlaybackMixIfNeeded(
                in: archive, playbackMixer: mixer, stagingDirectory: staging
            )
            assertTrue(retried, "the kept mix is compressed on the next pass")
            assertEqual(mixer.destinations.count, 1, "the kept mix is reused, not mixed again")
            assertTrue(FileManager.default.fileExists(atPath: archive.appendingPathComponent("playback.m4a").path),
                "the finished M4A lands next to the meeting")
            assertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), [running.lastPathComponent],
                "the kept mix is removed once compressed")
        } catch { assertTrue(false, "playback fallback fixture failed: \(error)") }
    }

    await runSuite("MeetingAudioStorageManager does not promote shortened failed-queue audio") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let audioRoot = directory.appendingPathComponent("audio", isDirectory: true)
            let archive = makeFailedMeetingAudioDirectory(in: audioRoot)
            let source = archive.appendingPathComponent("microphone.wav")
            let destination = archive.appendingPathComponent("microphone.m4a")
            let shortWAV = directory.appendingPathComponent("short.wav")
            try writeFloatWAV(samples: Array(repeating: 0.1, count: 96_000), to: source)
            try writeFloatWAV(samples: Array(repeating: 0.1, count: 24_000), to: shortWAV)
            try await AVFoundationMeetingAudioConverter().convertWAVToM4A(sourceURL: shortWAV, destinationURL: destination)
            var updates = 0
            let result = await MeetingAudioStorageManager.compressFailedTranscriptionAudio(
                candidates: [.init(id: UUID(), micAudioURL: source, systemAudioURL: nil)],
                audioArchiveRoot: audioRoot,
                converter: ShortenedMeetingAudioConverter(shortSource: shortWAV, shouldFail: true)
            ) { _ in updates += 1; return true }
            assertEqual(updates, 0, "never repoint a retry row to an incomplete replacement")
            assertEqual(result.updatedEntries, 0, "failed queue must retain original identity")
            assertTrue(FileManager.default.fileExists(atPath: source.path), "original failed audio remains retryable")
        } catch { assertTrue(false, "failed-queue codec fixture setup failed: \(error)") }
    }

    runSuite("MeetingAudioStorageManager prunes retained audio by transcript age") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let oldTranscript = try! makeTranscript(named: "Old Call", in: directory, ageDays: 8)
        let newTranscript = try! makeTranscript(named: "New Call", in: directory, ageDays: 2)
        let oldAudio = makeAudioDirectory(for: oldTranscript)
        let newAudio = makeAudioDirectory(for: newTranscript)
        try! Data("m4a".utf8).write(to: oldAudio.appendingPathComponent("recording.m4a"))
        try! Data("m4a".utf8).write(to: newAudio.appendingPathComponent("recording.m4a"))

        let removed = MeetingAudioStorageManager.pruneRetainedAudio(
            in: directory,
            retentionWindow: .sevenDays,
            now: Date()
        )

        assertEqual(removed, 1, "only old retained audio should be deleted")
        assertFalse(FileManager.default.fileExists(atPath: oldAudio.path), "old audio directory should be removed")
        assertTrue(FileManager.default.fileExists(atPath: oldTranscript.path), "old transcript should stay")
        assertTrue(FileManager.default.fileExists(atPath: newAudio.path), "new audio directory should stay")
    }

    runSuite("MeetingAudioStorageManager leaves non-Transcripted markdown audio alone") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let noteURL = directory.appendingPathComponent("Notes").appendingPathExtension("md")
        try! "# Notes\n\nPlain user markdown.".write(to: noteURL, atomically: true, encoding: .utf8)
        try! FileManager.default.setAttributes(
            [.modificationDate: Calendar.current.date(byAdding: .day, value: -31, to: Date())!],
            ofItemAtPath: noteURL.path
        )
        let audioDirectory = makeAudioDirectory(for: noteURL)
        let userAudio = audioDirectory.appendingPathComponent("recording.wav")
        try! Data("wav".utf8).write(to: userAudio)

        let removed = MeetingAudioStorageManager.pruneRetainedAudio(
            in: directory,
            retentionWindow: .sevenDays,
            now: Date()
        )

        assertEqual(removed, 0, "plain markdown should not qualify a folder for retention cleanup")
        assertTrue(FileManager.default.fileExists(atPath: userAudio.path), "user audio should stay")
    }
}

/// Renames a transcript right after the folder is first listed.
private final class RenameAfterListing: FileManager, @unchecked Sendable {
    private var pending: URL?

    init(_ url: URL) {
        pending = url
        super.init()
    }

    override func contentsOfDirectory(
        at url: URL, includingPropertiesForKeys keys: [URLResourceKey]?, options mask: DirectoryEnumerationOptions = []
    ) throws -> [URL] {
        let files = try super.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: mask)
        if let file = pending {
            pending = nil
            try moveItem(at: file, to: file.deletingLastPathComponent().appendingPathComponent("Renamed.md"))
        }
        return files
    }
}

private struct ShortenedMeetingAudioConverter: MeetingAudioFileConverting {
    let shortSource: URL
    let shouldFail: Bool

    func convertWAVToM4A(sourceURL: URL, destinationURL: URL) async throws {
        if shouldFail { throw MeetingAudioStorageError.conversionFailed }
        try await AVFoundationMeetingAudioConverter().convertWAVToM4A(sourceURL: shortSource, destinationURL: destinationURL)
    }
}

private final class RecordingPlaybackMixer: MeetingAudioPlaybackMixing {
    private(set) var destinations = [URL]()

    func createPlaybackWAV(microphoneURL: URL, systemURL: URL, destinationURL: URL, fileManager: FileManager) async throws {
        destinations.append(destinationURL)
        try await AVFoundationMeetingAudioPlaybackMixer().createPlaybackWAV(
            microphoneURL: microphoneURL, systemURL: systemURL, destinationURL: destinationURL, fileManager: fileManager
        )
    }
}

private func makeMeetingAudioStorageTestDirectory() -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("MeetingAudioStorageManagerTests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func makeFailedMeetingAudioDirectory(in audioRoot: URL) -> URL {
    let directory = audioRoot
        .appendingPathComponent("Failed_2026-05-08_15-29-13_83A63B2D_audio", isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func makeTranscript(named name: String, in directory: URL, ageDays: Int) throws -> URL {
    let url = directory.appendingPathComponent(name).appendingPathExtension("md")
    let date = Calendar.current.date(byAdding: .day, value: -ageDays, to: Date())!
    let dateText = transcriptDateFormatter.string(from: date)
    let timeText = transcriptTimeFormatter.string(from: date)
    try """
    ---
    capture_id: "\(UUID().uuidString)"
    capture_type: meeting
    transcript_id: "\(UUID().uuidString)"
    date: "\(dateText)"
    time: "\(timeText)"
    duration: "1:00"
    total_word_count: "4"
    mic_utterances: "1"
    system_utterances: "0"
    ---

    ## Full Transcript

    **[00:00] [Mic/You]**
    Test transcript body.
    """.write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    return url
}

private let transcriptDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter
}()

private let transcriptTimeFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "HH:mm:ss"
    return formatter
}()

private func makeAudioDirectory(for transcriptURL: URL) -> URL {
    let directory = transcriptURL
        .deletingLastPathComponent()
        .appendingPathComponent("audio", isDirectory: true)
        .appendingPathComponent("\(transcriptURL.deletingPathExtension().lastPathComponent)_audio", isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func writeFloatWAV(samples: [Float], to url: URL, sampleRate: Double = 48_000) throws {
    let channels = [samples]
    let frameCount = samples.count
    guard let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: sampleRate,
        channels: AVAudioChannelCount(channels.count),
        interleaved: false
    ), let buffer = AVAudioPCMBuffer(
        pcmFormat: format,
        frameCapacity: AVAudioFrameCount(frameCount)
    ) else {
        throw MeetingAudioStorageError.mixBufferAllocationFailed
    }

    buffer.frameLength = AVAudioFrameCount(frameCount)
    for (channel, samples) in channels.enumerated() {
        samples.withUnsafeBufferPointer { pointer in
            guard let base = pointer.baseAddress,
                  let destination = buffer.floatChannelData?[channel] else {
                return
            }
            destination.update(from: base, count: samples.count)
        }
    }

    let file = try AVAudioFile(
        forWriting: url,
        settings: format.settings,
        commonFormat: format.commonFormat,
        interleaved: format.isInterleaved
    )
    try file.write(from: buffer)
}
