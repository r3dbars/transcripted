import AVFoundation
import Foundation

func testMeetingAudioStorageManager() async {
    await runSuite("A cancelled launch sweep leaves expired retained audio on disk") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = try! makeTranscript(named: "Expired Call", in: directory, ageDays: 40)
        let source = makeAudioDirectory(for: transcript).appendingPathComponent("recording.wav")
        try! Data("wav".utf8).write(to: source)

        let result = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await MeetingAudioStorageManager.processExistingRetainedAudio(
                in: directory, retentionWindow: .thirtyDays
            )
        }.value

        assertEqual(result, .init(scannedDirectories: 0, convertedFiles: 0, prunedDirectories: 0))
        assertTrue(FileManager.default.fileExists(atPath: source.path), "cancelled sweep must leave expired audio for another pass")
    }

    await runSuite("Launch sweep cancellation finishes the current replacement and leaves later WAVs") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var archives: [URL] = []
        for meeting in ["First Call", "Second Call"] {
            let transcript = try! makeTranscript(named: meeting, in: directory, ageDays: 1)
            let archive = makeAudioDirectory(for: transcript)
            archives.append(archive)
            for stem in ["recording", "recording-2"] {
                try! Data("wav".utf8).write(to: archive.appendingPathComponent("\(stem).wav"))
            }
        }

        let result = await Task {
            await MeetingAudioStorageManager.processExistingRetainedAudio(
                in: directory,
                retentionWindow: .never,
                converter: FakeMeetingAudioConverter(cancelAfterWriting: true),
                validator: FakeMeetingAudioValidator()
            )
        }.value

        let files = archives.flatMap { try! FileManager.default.contentsOfDirectory(atPath: $0.path) }
        assertEqual(result.convertedFiles, 1, "count the replacement made before stopping")
        assertTrue(result.changedArtifacts, "the caller must refresh cached playback paths")
        assertEqual(files.filter { $0.hasSuffix(".wav") }.count, 3, "leave the other originals for the next sweep")
        assertEqual(files.filter { $0.hasSuffix(".m4a") && !$0.hasPrefix(".") }.count, 1, "publish the current replacement")
        assertFalse(files.contains(where: { $0.hasPrefix(".") }), "leave no temporary output")
    }

    await runSuite("Launch sweep cancellation publishes a completed playback mix before stopping") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = try! makeTranscript(named: "Mixed Call", in: directory, ageDays: 1)
        let archive = makeAudioDirectory(for: transcript)
        for name in ["microphone.wav", "system_audio.wav"] {
            try! Data("m4a".utf8).write(to: archive.appendingPathComponent(name))
        }

        let result = await Task {
            await MeetingAudioStorageManager.processExistingRetainedAudio(
                in: directory,
                retentionWindow: .never,
                converter: FakeMeetingAudioConverter(),
                validator: FakeMeetingAudioValidator(),
                playbackMixer: FakeMeetingAudioPlaybackMixer(cancelAfterWriting: true)
            )
        }.value

        assertEqual(result.createdPlaybackMixes, 1, "count the validated playback mix")
        assertEqual(result.convertedFiles, 0, "defer compression after cancellation")
        let files = try! FileManager.default.contentsOfDirectory(atPath: archive.path)
        assertEqual(Set(files), Set(["microphone.wav", "system_audio.wav", "playback.wav"]))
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

    await runSuite("MeetingAudioStorageManager converts WAVs to M4A before deleting originals") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let transcriptURL = try! makeTranscript(named: "Customer Call", in: directory, ageDays: 1)
        let audioDirectory = makeAudioDirectory(for: transcriptURL)
        let wavURL = audioDirectory.appendingPathComponent("system_audio.wav")
        let m4aURL = audioDirectory.appendingPathComponent("system_audio.m4a")
        try! Data("wav".utf8).write(to: wavURL)

        let converted = await MeetingAudioStorageManager.compressWAVAudio(
            in: audioDirectory,
            converter: FakeMeetingAudioConverter(),
            validator: FakeMeetingAudioValidator()
        )

        assertEqual(converted, 1, "one WAV file should be converted")
        assertFalse(FileManager.default.fileExists(atPath: wavURL.path), "original WAV should be removed after conversion")
        assertTrue(
            FileManager.default.fileExists(atPath: m4aURL.path),
            "compressed M4A should exist"
        )
        assertEqual(posixPermissions(at: m4aURL), 0o600, "converted audio should be restricted to the owner")
    }

    await runSuite("MeetingAudioStorageManager keeps WAVs when conversion fails") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let transcriptURL = try! makeTranscript(named: "Risky Call", in: directory, ageDays: 1)
        let audioDirectory = makeAudioDirectory(for: transcriptURL)
        let wavURL = audioDirectory.appendingPathComponent("microphone.wav")
        try! Data("wav".utf8).write(to: wavURL)

        let converted = await MeetingAudioStorageManager.compressWAVAudio(
            in: audioDirectory,
            converter: FakeMeetingAudioConverter(shouldFail: true),
            validator: FakeMeetingAudioValidator()
        )

        assertEqual(converted, 0, "failed conversion should not count as converted")
        assertTrue(FileManager.default.fileExists(atPath: wavURL.path), "WAV should remain when conversion fails")
        assertFalse(
            FileManager.default.fileExists(atPath: audioDirectory.appendingPathComponent("microphone.m4a").path),
            "failed conversion should not leave a final M4A"
        )
    }

    await runSuite("MeetingAudioStorageManager reports swallowed conversion failures") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let transcriptURL = try! makeTranscript(named: "Risky Call", in: directory, ageDays: 1)
        let audioDirectory = makeAudioDirectory(for: transcriptURL)
        try! Data("wav".utf8).write(to: audioDirectory.appendingPathComponent("microphone.wav"))

        var reported: [MeetingAudioMaintenanceFailure] = []
        MeetingAudioStorageManager.setMaintenanceFailureHandler { reported.append($0) }
        defer { MeetingAudioStorageManager.setMaintenanceFailureHandler(nil) }

        _ = await MeetingAudioStorageManager.compressWAVAudio(
            in: audioDirectory,
            converter: FakeMeetingAudioConverter(shouldFail: true),
            validator: FakeMeetingAudioValidator()
        )

        assertEqual(reported.count, 1, "a failed conversion should report exactly one maintenance failure")
        assertEqual(reported.first?.operation ?? "", "wav_to_m4a", "failure should carry the operation name")
        assertFalse(
            reported.first?.errorDomain.isEmpty ?? true,
            "failure should carry the error domain for triage"
        )
    }

    await runSuite("MeetingAudioStorageManager does not trust unusable existing M4A files") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let transcriptURL = try! makeTranscript(named: "Invalid Existing Audio", in: directory, ageDays: 1)
        let audioDirectory = makeAudioDirectory(for: transcriptURL)
        let wavURL = audioDirectory.appendingPathComponent("recording.wav")
        let m4aURL = audioDirectory.appendingPathComponent("recording.m4a")
        try! Data("wav".utf8).write(to: wavURL)
        try! Data("not audio".utf8).write(to: m4aURL)

        let converted = await MeetingAudioStorageManager.compressWAVAudio(
            in: audioDirectory,
            converter: FakeMeetingAudioConverter(),
            validator: FakeMeetingAudioValidator()
        )

        assertEqual(converted, 1, "invalid existing M4A should be replaced by a fresh conversion")
        assertFalse(FileManager.default.fileExists(atPath: wavURL.path), "WAV should be removed only after replacement succeeds")
        assertEqual(try? Data(contentsOf: m4aURL), Data("m4a".utf8), "existing invalid M4A should be replaced")
    }

    await runSuite("MeetingAudioStorageManager keeps WAVs when converted M4A is unusable") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let transcriptURL = try! makeTranscript(named: "Bad Conversion", in: directory, ageDays: 1)
        let audioDirectory = makeAudioDirectory(for: transcriptURL)
        let wavURL = audioDirectory.appendingPathComponent("recording.wav")
        try! Data("wav".utf8).write(to: wavURL)

        let converted = await MeetingAudioStorageManager.compressWAVAudio(
            in: audioDirectory,
            converter: FakeMeetingAudioConverter(output: Data("bad".utf8)),
            validator: FakeMeetingAudioValidator()
        )

        assertEqual(converted, 0, "unusable converted audio should not count as converted")
        assertTrue(FileManager.default.fileExists(atPath: wavURL.path), "WAV should remain when validation fails")
        assertFalse(
            FileManager.default.fileExists(atPath: audioDirectory.appendingPathComponent("recording.m4a").path),
            "bad temp output should not be promoted to final M4A"
        )
    }

    await runSuite("MeetingAudioStorageManager removes WAV when existing M4A is already usable") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let transcriptURL = try! makeTranscript(named: "Already Converted", in: directory, ageDays: 1)
        let audioDirectory = makeAudioDirectory(for: transcriptURL)
        let wavURL = audioDirectory.appendingPathComponent("recording.wav")
        let m4aURL = audioDirectory.appendingPathComponent("recording.m4a")
        try! Data("wav".utf8).write(to: wavURL)
        try! Data("m4a".utf8).write(to: m4aURL)
        try! FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: m4aURL.path)

        let converted = await MeetingAudioStorageManager.compressWAVAudio(
            in: audioDirectory,
            converter: FakeMeetingAudioConverter(shouldFail: true),
            validator: FakeMeetingAudioValidator()
        )

        assertEqual(converted, 0, "already converted audio should not run conversion again")
        assertFalse(FileManager.default.fileExists(atPath: wavURL.path), "duplicate WAV should be removed when M4A is usable")
        assertEqual(posixPermissions(at: m4aURL), 0o600, "existing retained M4A should be tightened before deleting WAV")
    }

    await runSuite("MeetingAudioStorageManager tightens M4A-only retained audio") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let transcriptURL = try! makeTranscript(named: "M4A Only", in: directory, ageDays: 1)
        let audioDirectory = makeAudioDirectory(for: transcriptURL)
        let m4aURL = audioDirectory.appendingPathComponent("recording.m4a")
        try! Data("m4a".utf8).write(to: m4aURL)
        try! FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: m4aURL.path)

        let result = await MeetingAudioStorageManager.processExistingRetainedAudio(
            in: directory,
            retentionWindow: .never,
            converter: FakeMeetingAudioConverter(shouldFail: true),
            validator: FakeMeetingAudioValidator()
        )

        assertEqual(
            result,
            MeetingAudioStorageMaintenanceResult(scannedDirectories: 1, convertedFiles: 0, prunedDirectories: 0),
            "M4A-only archives should still be scanned for permission hardening"
        )
        assertEqual(posixPermissions(at: m4aURL), 0o600, "existing retained M4A should be owner-only")
    }

    await runSuite("MeetingAudioStorageManager creates playback mix before compressing live split audio") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let transcriptURL = try! makeTranscript(named: "Live Split Call", in: directory, ageDays: 1)
        let audioDirectory = makeAudioDirectory(for: transcriptURL)
        let micWAV = audioDirectory.appendingPathComponent("microphone.wav")
        let systemWAV = audioDirectory.appendingPathComponent("system_audio.wav")
        try! Data("mic".utf8).write(to: micWAV)
        try! Data("system".utf8).write(to: systemWAV)

        await MeetingAudioStorageManager.processSavedTranscript(
            at: transcriptURL,
            retentionWindow: .never,
            converter: FakeMeetingAudioConverter(),
            validator: FakeMeetingAudioValidator(),
            playbackMixer: FakeMeetingAudioPlaybackMixer()
        )

        assertTrue(
            FileManager.default.fileExists(atPath: audioDirectory.appendingPathComponent("playback.m4a").path),
            "saved live meetings should get one derived playback file"
        )
        assertTrue(
            FileManager.default.fileExists(atPath: audioDirectory.appendingPathComponent("microphone.m4a").path),
            "raw microphone audio should remain available after playback mix generation"
        )
        assertTrue(
            FileManager.default.fileExists(atPath: audioDirectory.appendingPathComponent("system_audio.m4a").path),
            "raw system audio should remain available after playback mix generation"
        )
        assertFalse(FileManager.default.fileExists(atPath: micWAV.path), "raw mic WAV should still follow normal compression")
        assertFalse(FileManager.default.fileExists(atPath: systemWAV.path), "raw system WAV should still follow normal compression")
    }

    await runSuite("MeetingAudioStorageManager reports uncompressed playback mix backfills") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let transcriptURL = try! makeTranscript(named: "Compressed Split Backfill", in: directory, ageDays: 1)
        let audioDirectory = makeAudioDirectory(for: transcriptURL)
        try! Data("m4a".utf8).write(to: audioDirectory.appendingPathComponent("microphone.m4a"))
        try! Data("m4a".utf8).write(to: audioDirectory.appendingPathComponent("system_audio.m4a"))

        let result = await MeetingAudioStorageManager.processExistingRetainedAudio(
            in: directory,
            retentionWindow: .never,
            converter: FakeMeetingAudioConverter(shouldFail: true),
            validator: FakeMeetingAudioValidator(),
            playbackMixer: FakeMeetingAudioPlaybackMixer()
        )

        assertEqual(
            result,
            MeetingAudioStorageMaintenanceResult(
                scannedDirectories: 1,
                convertedFiles: 0,
                prunedDirectories: 0,
                createdPlaybackMixes: 1
            ),
            "backfill should report playback mix creation even when later M4A compression fails"
        )
        assertTrue(result.changedArtifacts, "playback mix creation should trigger Home cache refresh")
        assertTrue(
            FileManager.default.fileExists(atPath: audioDirectory.appendingPathComponent("playback.wav").path),
            "created playback WAV should remain usable when compression fails"
        )
        assertFalse(
            FileManager.default.fileExists(atPath: audioDirectory.appendingPathComponent("playback.m4a").path),
            "failed compression should not leave a fake M4A playback file"
        )
    }

    await runSuite("MeetingAudioStorageManager falls back to usable compressed split audio for playback mix") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let transcriptURL = try! makeTranscript(named: "Compressed Split Call", in: directory, ageDays: 1)
        let audioDirectory = makeAudioDirectory(for: transcriptURL)
        try! Data("corrupt mic".utf8).write(to: audioDirectory.appendingPathComponent("microphone.wav"))
        try! Data("m4a".utf8).write(to: audioDirectory.appendingPathComponent("microphone.m4a"))
        try! Data("corrupt system".utf8).write(to: audioDirectory.appendingPathComponent("system_audio.wav"))
        try! Data("m4a".utf8).write(to: audioDirectory.appendingPathComponent("system_audio.m4a"))

        let created = await MeetingAudioStorageManager.createPlaybackMixIfNeeded(
            in: audioDirectory,
            validator: FakeMeetingAudioValidator(),
            playbackMixer: FakeMeetingAudioPlaybackMixer(
                expectedMicrophoneLastPathComponent: "microphone.m4a",
                expectedSystemLastPathComponent: "system_audio.m4a"
            )
        )

        assertTrue(created, "usable compressed split audio should be enough to create playback")
        assertTrue(
            FileManager.default.fileExists(atPath: audioDirectory.appendingPathComponent("playback.wav").path),
            "playback mix should be written even when stale WAV siblings are unusable"
        )
    }

    await runSuite("MeetingAudioStorageManager keeps raw split audio when playback mix generation fails") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let transcriptURL = try! makeTranscript(named: "Mixer Failed Call", in: directory, ageDays: 1)
        let audioDirectory = makeAudioDirectory(for: transcriptURL)
        try! Data("mic".utf8).write(to: audioDirectory.appendingPathComponent("microphone.wav"))
        try! Data("system".utf8).write(to: audioDirectory.appendingPathComponent("system_audio.wav"))

        await MeetingAudioStorageManager.processSavedTranscript(
            at: transcriptURL,
            retentionWindow: .never,
            converter: FakeMeetingAudioConverter(),
            validator: FakeMeetingAudioValidator(),
            playbackMixer: FakeMeetingAudioPlaybackMixer(shouldFail: true)
        )

        assertFalse(
            FileManager.default.fileExists(atPath: audioDirectory.appendingPathComponent("playback.m4a").path),
            "a failed playback mix should not leave a fake final playback file"
        )
        assertTrue(
            FileManager.default.fileExists(atPath: audioDirectory.appendingPathComponent("microphone.m4a").path),
            "mic audio should survive playback mix failure"
        )
        assertTrue(
            FileManager.default.fileExists(atPath: audioDirectory.appendingPathComponent("system_audio.m4a").path),
            "system audio should survive playback mix failure"
        )
    }

    await runSuite("MeetingAudioStorageManager does not overwrite an existing playback mix") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let transcriptURL = try! makeTranscript(named: "Existing Mix Call", in: directory, ageDays: 1)
        let audioDirectory = makeAudioDirectory(for: transcriptURL)
        let playbackM4A = audioDirectory.appendingPathComponent("playback.m4a")
        try! Data("m4a".utf8).write(to: playbackM4A)
        try! Data("mic".utf8).write(to: audioDirectory.appendingPathComponent("microphone.wav"))
        try! Data("system".utf8).write(to: audioDirectory.appendingPathComponent("system_audio.wav"))

        await MeetingAudioStorageManager.processSavedTranscript(
            at: transcriptURL,
            retentionWindow: .never,
            converter: FakeMeetingAudioConverter(),
            validator: FakeMeetingAudioValidator(),
            playbackMixer: FakeMeetingAudioPlaybackMixer(shouldFail: true)
        )

        assertEqual(
            try? Data(contentsOf: playbackM4A),
            Data("m4a".utf8),
            "existing usable playback audio should not be regenerated"
        )
        assertTrue(
            FileManager.default.fileExists(atPath: audioDirectory.appendingPathComponent("microphone.m4a").path),
            "raw microphone audio should still be compressed normally"
        )
        assertTrue(
            FileManager.default.fileExists(atPath: audioDirectory.appendingPathComponent("system_audio.m4a").path),
            "raw system audio should still be compressed normally"
        )
    }

    await runSuite("MeetingAudioPlaybackMixer preserves quiet microphone speech across processing boundaries") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let systemURL = directory.appendingPathComponent("system_audio.wav")
        let micURL = directory.appendingPathComponent("microphone.wav")
        let playbackURL = directory.appendingPathComponent("playback.wav")
        let microphone: [Float] = (0..<9_001).map { frame in
            let amplitude: Float = (2_000..<3_000).contains(frame) ? 0.02 : 0.004
            return frame % 16 < 8 ? amplitude : -amplitude
        }
        try! writeFloatWAV(samples: Array(repeating: 0, count: microphone.count), to: systemURL)
        try! writeFloatWAV(samples: microphone, to: micURL)

        try! await AVFoundationMeetingAudioPlaybackMixer().createPlaybackWAV(
            microphoneURL: micURL,
            systemURL: systemURL,
            destinationURL: playbackURL,
            fileManager: .default
        )

        let samples = try! readFloatWAVSamples(from: playbackURL)
        assertEqual(samples.count, microphone.count, "the entire microphone timeline should survive")
        let maximumError = zip(samples, microphone).map { abs($0 - $1 * 0.90) }.max() ?? 1
        assertTrue(maximumError < 0.00001, "quiet speech must not be gated out or change gain at block boundaries")
    }

    await runSuite("MeetingAudioPlaybackMixer preserves independent microphone speech under louder system audio") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let systemURL = directory.appendingPathComponent("system_audio.wav")
        let micURL = directory.appendingPathComponent("microphone.wav")
        let playbackURL = directory.appendingPathComponent("playback.wav")
        let microphone: [Float] = (0..<4_097).map { $0 % 16 < 8 ? 0.08 : -0.08 }
        try! writeFloatWAV(samples: Array(repeating: 0.40, count: microphone.count), to: systemURL)
        try! writeFloatWAV(samples: microphone, to: micURL)
        let originalMicrophone = try! Data(contentsOf: micURL)
        let originalSystem = try! Data(contentsOf: systemURL)

        try! await AVFoundationMeetingAudioPlaybackMixer().createPlaybackWAV(
            microphoneURL: micURL,
            systemURL: systemURL,
            destinationURL: playbackURL,
            fileManager: .default
        )

        let samples = try! readFloatWAVSamples(from: playbackURL)
        let maximum = samples.map { abs($0) }.max() ?? 0
        assertEqual(samples.count, microphone.count, "both inputs should retain their complete timeline")
        let maximumError = zip(samples, microphone).map { abs($0 - (0.40 * 0.95 + $1 * 0.90)) }.max() ?? 1
        assertTrue(maximum <= 0.98, "generated playback audio should be limited")
        assertTrue(maximumError < 0.00001, "relative loudness is not evidence that microphone speech is speaker bleed")
        assertEqual(try! Data(contentsOf: micURL), originalMicrophone, "mixing must not rewrite microphone audio")
        assertEqual(try! Data(contentsOf: systemURL), originalSystem, "mixing must not rewrite system audio")
    }

    await runSuite("MeetingAudioPlaybackMixer limits overlapping loud audio at both polarities") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let systemURL = directory.appendingPathComponent("system_audio.wav")
        let micURL = directory.appendingPathComponent("microphone.wav")
        let playbackURL = directory.appendingPathComponent("playback.wav")
        let input: [Float] = (0..<5_001).map { $0 % 16 < 8 ? 0.80 : -0.80 }
        try! writeFloatWAV(samples: input, to: systemURL)
        try! writeFloatWAV(samples: input, to: micURL)

        try! await AVFoundationMeetingAudioPlaybackMixer().createPlaybackWAV(
            microphoneURL: micURL,
            systemURL: systemURL,
            destinationURL: playbackURL,
            fileManager: .default
        )

        let samples = try! readFloatWAVSamples(from: playbackURL)
        assertEqual(samples.count, input.count, "limiting must retain all frames")
        assertTrue(samples.allSatisfy { $0.isFinite && abs($0) <= 0.98 }, "overlapping audio must remain bounded")
        assertTrue(samples.contains { abs($0 - 0.98) < 0.00001 }, "positive overload should reach the limiter")
        assertTrue(samples.contains { abs($0 + 0.98) < 0.00001 }, "negative overload should reach the limiter")
    }

    await runSuite("MeetingAudioPlaybackMixer resamples split streams with different sample rates") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let systemURL = directory.appendingPathComponent("system_audio.wav")
        let micURL = directory.appendingPathComponent("microphone.wav")
        let playbackURL = directory.appendingPathComponent("playback.wav")
        try! writeFloatWAV(samples: Array(repeating: 0.25, count: 4096), to: systemURL, sampleRate: 48_000)
        try! writeFloatWAV(samples: Array(repeating: 0.18, count: 2048), to: micURL, sampleRate: 16_000)

        try! await AVFoundationMeetingAudioPlaybackMixer().createPlaybackWAV(
            microphoneURL: micURL,
            systemURL: systemURL,
            destinationURL: playbackURL,
            fileManager: .default
        )

        let samples = try! readFloatWAVSamples(from: playbackURL)
        let maximum = samples.map { abs($0) }.max() ?? 0
        assertTrue(samples.count >= 4096, "generated playback should contain the system stream after resampling")
        assertTrue(maximum <= 0.98, "resampled playback audio should be limited")
    }

    await runSuite("MeetingAudioPlaybackMixer retains quiet mono microphone in stereo playback and after system EOF") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let systemURL = directory.appendingPathComponent("system_audio.wav")
        let micURL = directory.appendingPathComponent("microphone.wav")
        let playbackURL = directory.appendingPathComponent("playback.wav")
        try! writeFloatWAV(channels: [Array(repeating: 0.20, count: 4_096), Array(repeating: -0.30, count: 4_096)], to: systemURL)
        try! writeFloatWAV(samples: Array(repeating: 0.004, count: 3_072), to: micURL, sampleRate: 16_000)

        try! await AVFoundationMeetingAudioPlaybackMixer().createPlaybackWAV(
            microphoneURL: micURL,
            systemURL: systemURL,
            destinationURL: playbackURL,
            fileManager: .default
        )

        let file = try! AVAudioFile(forReading: playbackURL)
        assertEqual(file.processingFormat.channelCount, AVAudioChannelCount(2), "stereo system channels should be preserved")
        assertEqual(file.processingFormat.sampleRate, 48_000, "microphone should be resampled to the system rate")
        assertTrue(abs(Int(file.length) - 9_216) <= 32, "the longer resampled microphone timeline should survive")
        for channel in 0..<2 {
            let samples = try! readFloatWAVSamples(from: playbackURL, channel: channel)
            let systemSample: Float = channel == 0 ? 0.20 : -0.30
            let overlap = samples.dropFirst(512).prefix(3_000)
            assertTrue(overlap.count == 3_000, "overlap must contain the expected frames")
            assertTrue(overlap.allSatisfy { abs($0 - (systemSample * 0.95 + 0.004 * 0.90)) < 0.0001 },
                "quiet mono microphone should contribute to each stereo channel")
            let tail = samples.dropFirst(5_000).prefix(3_000)
            assertTrue(tail.count == 3_000, "microphone tail must remain after system audio ends")
            assertTrue(tail.allSatisfy { abs($0 - 0.004 * 0.90) < 0.0001 }, "quiet microphone tail must not be muted")
        }
    }

    await runSuite("MeetingAudioStorageManager ignores unrelated WAV files") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let transcriptURL = try! makeTranscript(named: "Mixed Audio", in: directory, ageDays: 1)
        let audioDirectory = makeAudioDirectory(for: transcriptURL)
        let unrelatedWAV = audioDirectory.appendingPathComponent("voice-memo.wav")
        try! Data("wav".utf8).write(to: unrelatedWAV)

        let converted = await MeetingAudioStorageManager.compressWAVAudio(
            in: audioDirectory,
            converter: FakeMeetingAudioConverter(),
            validator: FakeMeetingAudioValidator()
        )

        assertEqual(converted, 0, "unrelated WAVs should not be treated as app-owned retained audio")
        assertTrue(FileManager.default.fileExists(atPath: unrelatedWAV.path), "unrelated WAV should stay in place")
        assertFalse(
            FileManager.default.fileExists(atPath: audioDirectory.appendingPathComponent("voice-memo.m4a").path),
            "unrelated WAV should not be converted"
        )
    }

    await runSuite("MeetingAudioStorageManager removes only old Transcripted temp audio files") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let now = Date()
        let transcriptURL = try! makeTranscript(named: "Temp Cleanup", in: directory, ageDays: 1)
        let audioDirectory = makeAudioDirectory(for: transcriptURL)
        let finalM4A = audioDirectory.appendingPathComponent("recording.m4a")
        let oldTemp = audioDirectory.appendingPathComponent(".recording-092B8B54-B598-4796-9573-00E0D9FC9EE1.m4a")
        let longRunningTemp = audioDirectory.appendingPathComponent(".recording-3F5531EE-C352-429F-A10F-EC978BBC2927.m4a")
        let oldPlaybackTemp = audioDirectory.appendingPathComponent(".playback-86CE71C0-7B0D-43BC-8A3F-68C36195C8C6.wav")
        let longRunningPlaybackTemp = audioDirectory.appendingPathComponent(".playback-196F0C64-898B-41E1-8062-7B2F3A2ED03E.wav")
        let unrelatedHiddenFile = audioDirectory.appendingPathComponent(".user-note.m4a")
        let unrelatedHiddenWAV = audioDirectory.appendingPathComponent(".user-note.wav")
        try! Data("m4a".utf8).write(to: finalM4A)
        try! Data("old".utf8).write(to: oldTemp)
        try! Data("active".utf8).write(to: longRunningTemp)
        try! Data("old playback".utf8).write(to: oldPlaybackTemp)
        try! Data("active playback".utf8).write(to: longRunningPlaybackTemp)
        try! Data("user".utf8).write(to: unrelatedHiddenFile)
        try! Data("user wav".utf8).write(to: unrelatedHiddenWAV)
        try! FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-7 * 60 * 60)],
            ofItemAtPath: oldTemp.path
        )
        try! FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-2 * 60 * 60)],
            ofItemAtPath: longRunningTemp.path
        )
        try! FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-7 * 60 * 60)],
            ofItemAtPath: oldPlaybackTemp.path
        )
        try! FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-2 * 60 * 60)],
            ofItemAtPath: longRunningPlaybackTemp.path
        )
        try! FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-7 * 60 * 60)],
            ofItemAtPath: unrelatedHiddenFile.path
        )
        try! FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-7 * 60 * 60)],
            ofItemAtPath: unrelatedHiddenWAV.path
        )

        let converted = await MeetingAudioStorageManager.compressWAVAudio(
            in: audioDirectory,
            now: now,
            converter: FakeMeetingAudioConverter(),
            validator: FakeMeetingAudioValidator()
        )

        assertEqual(converted, 0, "temp cleanup should not count as a WAV conversion")
        assertFalse(FileManager.default.fileExists(atPath: oldTemp.path), "old app-owned temp file should be removed")
        assertFalse(
            FileManager.default.fileExists(atPath: oldPlaybackTemp.path),
            "old playback temp WAV should be removed"
        )
        assertTrue(FileManager.default.fileExists(atPath: longRunningTemp.path), "long-running conversion temp files should not be removed too early")
        assertTrue(
            FileManager.default.fileExists(atPath: longRunningPlaybackTemp.path),
            "long-running playback temp WAV should not be removed too early"
        )
        assertTrue(FileManager.default.fileExists(atPath: unrelatedHiddenFile.path), "unrelated hidden M4A should not be removed")
        assertTrue(FileManager.default.fileExists(atPath: unrelatedHiddenWAV.path), "unrelated hidden WAV should not be removed")
        assertTrue(FileManager.default.fileExists(atPath: finalM4A.path), "final M4A should stay")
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

    runSuite("MeetingAudioStorageManager retention never touches saved voices") {
        // The default library sits next to the app's state and tmp folders, so
        // lay the fixture out the same way: captures/meetings beside the
        // speaker databases and saved speaker clips.
        let appSupport = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: appSupport) }
        let meetings = appSupport.appendingPathComponent("captures/meetings", isDirectory: true)
        let state = appSupport.appendingPathComponent("state", isDirectory: true)
        let clips = appSupport.appendingPathComponent("tmp/recordings/speaker_clips", isDirectory: true)
        for folder in [meetings, state, clips] {
            try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let speakerDB = state.appendingPathComponent("speakers.sqlite")
        let redimnetDB = state.appendingPathComponent("speakers_redimnet2-b4.sqlite")
        let savedClip = clips.appendingPathComponent("maya-lindqvist.wav")
        for file in [speakerDB, redimnetDB, savedClip] {
            try! Data("voice".utf8).write(to: file)
        }

        let oldTranscript = try! makeTranscript(named: "Old Standup", in: meetings, ageDays: 40)
        let oldAudio = makeAudioDirectory(for: oldTranscript)
        try! Data("wav".utf8).write(to: oldAudio.appendingPathComponent("microphone.wav"))
        try! Data("wav".utf8).write(to: oldAudio.appendingPathComponent("system_audio.wav"))

        let removed = MeetingAudioStorageManager.pruneRetainedAudio(
            in: meetings,
            retentionWindow: .sevenDays,
            now: Date()
        )

        assertEqual(removed, 1, "the old meeting's audio should be pruned")
        assertFalse(FileManager.default.fileExists(atPath: oldAudio.path), "old meeting audio should be gone")
        assertTrue(FileManager.default.fileExists(atPath: oldTranscript.path), "the transcript should stay")
        assertTrue(FileManager.default.fileExists(atPath: speakerDB.path), "voiceprints should stay")
        assertTrue(FileManager.default.fileExists(atPath: redimnetDB.path), "the ReDimNet2 voiceprints should stay")
        assertTrue(FileManager.default.fileExists(atPath: savedClip.path), "saved speaker clips should stay")
    }

    runSuite("MeetingAudioStorageManager prunes by transcript frontmatter date") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let oldTranscript = try! makeTranscript(named: "Edited Old Call", in: directory, ageDays: 31)
        let oldAudio = makeAudioDirectory(for: oldTranscript)
        try! Data("m4a".utf8).write(to: oldAudio.appendingPathComponent("recording.m4a"))
        try! FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: oldTranscript.path)

        let removed = MeetingAudioStorageManager.pruneRetainedAudio(
            in: directory,
            retentionWindow: .thirtyDays,
            now: Date()
        )

        assertEqual(removed, 1, "frontmatter date should drive retention even when markdown mtime is fresh")
        assertFalse(FileManager.default.fileExists(atPath: oldAudio.path), "old frontmatter date should prune audio")
        assertTrue(FileManager.default.fileExists(atPath: oldTranscript.path), "transcript should stay")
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

    await runSuite("MeetingAudioStorageManager ignores forged meeting-like markdown") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let date = Calendar.current.date(byAdding: .day, value: -31, to: Date())!
        let dateText = transcriptDateFormatter.string(from: date)
        let timeText = transcriptTimeFormatter.string(from: date)
        let noteURL = directory.appendingPathComponent("Forged Meeting").appendingPathExtension("md")
        try! """
        ---
        capture_type: meeting
        date: "\(dateText)"
        time: "\(timeText)"
        duration: "1:00"
        total_word_count: "4"
        ---

        ## Full Transcript

        User-owned transcript-shaped note.
        """.write(to: noteURL, atomically: true, encoding: .utf8)
        let audioDirectory = makeAudioDirectory(for: noteURL)
        let userAudio = audioDirectory.appendingPathComponent("recording.wav")
        try! Data("wav".utf8).write(to: userAudio)

        let result = await MeetingAudioStorageManager.processExistingRetainedAudio(
            in: directory,
            retentionWindow: .thirtyDays,
            now: Date(),
            converter: FakeMeetingAudioConverter(),
            validator: FakeMeetingAudioValidator()
        )

        assertEqual(
            result,
            MeetingAudioStorageMaintenanceResult(scannedDirectories: 0, convertedFiles: 0, prunedDirectories: 0),
            "markdown needs Transcripted meeting IDs before storage maintenance owns its audio"
        )
        assertTrue(FileManager.default.fileExists(atPath: userAudio.path), "user audio should stay")
        assertFalse(
            FileManager.default.fileExists(atPath: audioDirectory.appendingPathComponent("recording.m4a").path),
            "forged meeting-like markdown should not trigger backfill conversion"
        )
    }

    runSuite("MeetingAudioStorageManager ignores symlinked audio directories") {
        let directory = makeMeetingAudioStorageTestDirectory()
        let externalDirectory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        defer { try? FileManager.default.removeItem(at: externalDirectory) }

        let transcriptURL = try! makeTranscript(named: "Symlink Call", in: directory, ageDays: 31)
        let audioRoot = transcriptURL
            .deletingLastPathComponent()
            .appendingPathComponent("audio", isDirectory: true)
        try! FileManager.default.createDirectory(at: audioRoot, withIntermediateDirectories: true)
        let externalAudioDirectory = externalDirectory.appendingPathComponent("Symlink Call_audio", isDirectory: true)
        try! FileManager.default.createDirectory(at: externalAudioDirectory, withIntermediateDirectories: true)
        let externalAudio = externalAudioDirectory.appendingPathComponent("recording.m4a")
        try! Data("m4a".utf8).write(to: externalAudio)
        let symlinkURL = audioRoot.appendingPathComponent("Symlink Call_audio", isDirectory: true)
        try! FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: externalAudioDirectory)

        let removed = MeetingAudioStorageManager.pruneRetainedAudio(
            in: directory,
            retentionWindow: .thirtyDays,
            now: Date()
        )

        assertEqual(removed, 0, "symlinked audio directories should never be pruned")
        assertTrue(FileManager.default.fileExists(atPath: externalAudio.path), "external symlink target should stay untouched")
        assertTrue(FileManager.default.fileExists(atPath: symlinkURL.path), "symlink should stay untouched")
    }

    runSuite("MeetingAudioStorageManager prunes only managed files from mixed directories") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let transcriptURL = try! makeTranscript(named: "Mixed Retention", in: directory, ageDays: 31)
        let audioDirectory = makeAudioDirectory(for: transcriptURL)
        let managedAudio = audioDirectory.appendingPathComponent("recording.m4a")
        let unrelatedAudio = audioDirectory.appendingPathComponent("voice-memo.wav")
        try! Data("m4a".utf8).write(to: managedAudio)
        try! Data("wav".utf8).write(to: unrelatedAudio)

        let removed = MeetingAudioStorageManager.pruneRetainedAudio(
            in: directory,
            retentionWindow: .thirtyDays,
            now: Date()
        )

        assertEqual(removed, 1, "managed audio should be pruned")
        assertFalse(FileManager.default.fileExists(atPath: managedAudio.path), "managed audio should be removed")
        assertTrue(FileManager.default.fileExists(atPath: unrelatedAudio.path), "unrelated audio should stay")
        assertTrue(FileManager.default.fileExists(atPath: audioDirectory.path), "mixed directory should stay for unrelated files")
    }

    runSuite("MeetingAudioStorageManager never window does not prune") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let transcriptURL = try! makeTranscript(named: "Archive Call", in: directory, ageDays: 90)
        let audioDirectory = makeAudioDirectory(for: transcriptURL)
        try! Data("m4a".utf8).write(to: audioDirectory.appendingPathComponent("recording.m4a"))

        let removed = MeetingAudioStorageManager.pruneRetainedAudio(
            in: directory,
            retentionWindow: .never,
            now: Date()
        )

        assertEqual(removed, 0, "never should not delete retained audio")
        assertTrue(FileManager.default.fileExists(atPath: audioDirectory.path), "audio directory should remain")
    }

    await runSuite("MeetingAudioStorageManager backfills existing transcript audio") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let transcriptURL = try! makeTranscript(named: "Existing Call", in: directory, ageDays: 1)
        let audioDirectory = makeAudioDirectory(for: transcriptURL)
        let wavURL = audioDirectory.appendingPathComponent("recording.wav")
        try! Data("wav".utf8).write(to: wavURL)

        let result = await MeetingAudioStorageManager.processExistingRetainedAudio(
            in: directory,
            retentionWindow: .never,
            converter: FakeMeetingAudioConverter(),
            validator: FakeMeetingAudioValidator()
        )

        assertEqual(
            result,
            MeetingAudioStorageMaintenanceResult(scannedDirectories: 1, convertedFiles: 1, prunedDirectories: 0),
            "existing transcript audio should be scanned and compressed"
        )
        assertFalse(FileManager.default.fileExists(atPath: wavURL.path), "old WAV should be removed after backfill conversion")
        assertTrue(
            FileManager.default.fileExists(atPath: audioDirectory.appendingPathComponent("recording.m4a").path),
            "backfill should leave compressed audio"
        )
    }

    await runSuite("MeetingAudioStorageManager skips failed audio without a transcript") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let failedAudioDirectory = directory
            .appendingPathComponent("audio", isDirectory: true)
            .appendingPathComponent("Failed_2026-05-04_audio", isDirectory: true)
        try? FileManager.default.createDirectory(at: failedAudioDirectory, withIntermediateDirectories: true)
        let wavURL = failedAudioDirectory.appendingPathComponent("recording.wav")
        try! Data("wav".utf8).write(to: wavURL)

        let result = await MeetingAudioStorageManager.processExistingRetainedAudio(
            in: directory,
            retentionWindow: .sevenDays,
            now: Date(),
            converter: FakeMeetingAudioConverter(),
            validator: FakeMeetingAudioValidator()
        )

        assertEqual(
            result,
            MeetingAudioStorageMaintenanceResult(scannedDirectories: 0, convertedFiles: 0, prunedDirectories: 0),
            "failed or orphaned audio should not be managed by transcript retention"
        )
        assertTrue(FileManager.default.fileExists(atPath: wavURL.path), "failed WAV should remain for the retry/delete flow")
    }

    await runSuite("MeetingAudioStorageManager compresses queue-tracked failed audio") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let audioRoot = directory.appendingPathComponent("audio", isDirectory: true)
        let failedAudioDirectory = audioRoot
            .appendingPathComponent("Failed_2026-05-08_15-29-13_83A63B2D_audio", isDirectory: true)
        try? FileManager.default.createDirectory(at: failedAudioDirectory, withIntermediateDirectories: true)
        let micWAV = failedAudioDirectory.appendingPathComponent("microphone.wav")
        let systemWAV = failedAudioDirectory.appendingPathComponent("system_audio.wav")
        try! Data("wav".utf8).write(to: micWAV)
        try! Data("wav".utf8).write(to: systemWAV)

        var updates = [FailedMeetingAudioCompressionUpdate]()
        let id = UUID()
        let result = await MeetingAudioStorageManager.compressFailedTranscriptionAudio(
            candidates: [
                FailedMeetingAudioCompressionCandidate(
                    id: id,
                    micAudioURL: micWAV,
                    systemAudioURL: systemWAV
                )
            ],
            audioArchiveRoot: audioRoot,
            converter: FakeMeetingAudioConverter(),
            validator: FakeMeetingAudioValidator()
        ) { update in
            updates.append(update)
            return true
        }

        assertEqual(
            result,
            FailedMeetingAudioCompressionResult(scannedEntries: 1, convertedFiles: 2, updatedEntries: 1),
            "queue-tracked failed WAVs should be compressed and persisted"
        )
        assertFalse(FileManager.default.fileExists(atPath: micWAV.path), "mic WAV should be removed after the queue points at M4A")
        assertFalse(FileManager.default.fileExists(atPath: systemWAV.path), "system WAV should be removed after the queue points at M4A")
        assertEqual(updates.count, 1, "failed queue should be updated once for the pair")
        assertEqual(updates.first?.id, id, "failed queue update should keep the original failed meeting id")
        assertEqual(updates.first?.micAudioURL.lastPathComponent, "microphone.m4a", "failed queue should point retries at compressed mic audio")
        assertEqual(updates.first?.systemAudioURL?.lastPathComponent, "system_audio.m4a", "failed queue should point retries at compressed system audio")
    }

    await runSuite("MeetingAudioStorageManager compresses system-only failed audio with placeholder mic") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let audioRoot = directory.appendingPathComponent("audio", isDirectory: true)
        let failedAudioDirectory = audioRoot
            .appendingPathComponent("Failed_2026-05-08_15-29-13_83A63B2D_audio", isDirectory: true)
        try? FileManager.default.createDirectory(at: failedAudioDirectory, withIntermediateDirectories: true)
        let placeholderWAV = failedAudioDirectory.appendingPathComponent("microphone_placeholder.wav")
        let systemWAV = failedAudioDirectory.appendingPathComponent("system_audio.wav")
        try! Data("wav".utf8).write(to: placeholderWAV)
        try! Data("wav".utf8).write(to: systemWAV)

        var updates = [FailedMeetingAudioCompressionUpdate]()
        let id = UUID()
        let result = await MeetingAudioStorageManager.compressFailedTranscriptionAudio(
            candidates: [
                FailedMeetingAudioCompressionCandidate(
                    id: id,
                    micAudioURL: placeholderWAV,
                    systemAudioURL: systemWAV
                )
            ],
            audioArchiveRoot: audioRoot,
            converter: FakeMeetingAudioConverter(),
            validator: FakeMeetingAudioValidator()
        ) { update in
            updates.append(update)
            return true
        }

        assertEqual(
            result,
            FailedMeetingAudioCompressionResult(scannedEntries: 1, convertedFiles: 2, updatedEntries: 1),
            "system-only failed audio should not be skipped by the placeholder mic track"
        )
        assertFalse(FileManager.default.fileExists(atPath: placeholderWAV.path), "placeholder WAV should be removed after persistence")
        assertFalse(FileManager.default.fileExists(atPath: systemWAV.path), "system WAV should be removed after persistence")
        assertEqual(updates.first?.micAudioURL.lastPathComponent, "microphone_placeholder.m4a", "placeholder mic should stay retryable after compression")
        assertEqual(updates.first?.systemAudioURL?.lastPathComponent, "system_audio.m4a", "system audio should be compressed")
    }

    await runSuite("MeetingAudioStorageManager compresses system-only failed audio with a collision-suffixed placeholder mic") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let audioRoot = directory.appendingPathComponent("audio", isDirectory: true)
        let failedAudioDirectory = audioRoot
            .appendingPathComponent("Failed_2026-05-08_15-29-13_83A63B2D_audio", isDirectory: true)
        try? FileManager.default.createDirectory(at: failedAudioDirectory, withIntermediateDirectories: true)
        let placeholderWAV = failedAudioDirectory.appendingPathComponent("microphone_placeholder-2.wav")
        let systemWAV = failedAudioDirectory.appendingPathComponent("system_audio.wav")
        try! Data("wav".utf8).write(to: placeholderWAV)
        try! Data("wav".utf8).write(to: systemWAV)

        var updates = [FailedMeetingAudioCompressionUpdate]()
        let id = UUID()
        let result = await MeetingAudioStorageManager.compressFailedTranscriptionAudio(
            candidates: [
                FailedMeetingAudioCompressionCandidate(
                    id: id,
                    micAudioURL: placeholderWAV,
                    systemAudioURL: systemWAV
                )
            ],
            audioArchiveRoot: audioRoot,
            converter: FakeMeetingAudioConverter(),
            validator: FakeMeetingAudioValidator()
        ) { update in
            updates.append(update)
            return true
        }

        assertEqual(
            result,
            FailedMeetingAudioCompressionResult(scannedEntries: 1, convertedFiles: 2, updatedEntries: 1),
            "an archiver collision suffix must not make the gate treat the directory as not ours"
        )
        assertFalse(FileManager.default.fileExists(atPath: placeholderWAV.path), "placeholder WAV should be removed after persistence")
        assertFalse(FileManager.default.fileExists(atPath: systemWAV.path), "system WAV should be removed after persistence")
        assertEqual(updates.first?.micAudioURL.lastPathComponent, "microphone_placeholder-2.m4a", "placeholder mic should stay retryable after compression")
        assertEqual(updates.first?.systemAudioURL?.lastPathComponent, "system_audio.m4a", "system audio should be compressed")
    }

    await runSuite("MeetingAudioStorageManager keeps failed WAVs if queue update fails") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let audioRoot = directory.appendingPathComponent("audio", isDirectory: true)
        let failedAudioDirectory = audioRoot
            .appendingPathComponent("Failed_2026-05-08_15-29-13_83A63B2D_audio", isDirectory: true)
        try? FileManager.default.createDirectory(at: failedAudioDirectory, withIntermediateDirectories: true)
        let micWAV = failedAudioDirectory.appendingPathComponent("microphone.wav")
        try! Data("wav".utf8).write(to: micWAV)

        let result = await MeetingAudioStorageManager.compressFailedTranscriptionAudio(
            candidates: [
                FailedMeetingAudioCompressionCandidate(
                    id: UUID(),
                    micAudioURL: micWAV,
                    systemAudioURL: nil
                )
            ],
            audioArchiveRoot: audioRoot,
            converter: FakeMeetingAudioConverter(),
            validator: FakeMeetingAudioValidator()
        ) { _ in
            false
        }

        assertEqual(
            result,
            FailedMeetingAudioCompressionResult(scannedEntries: 1, convertedFiles: 0, updatedEntries: 0),
            "conversion should not count if the retry queue cannot be updated"
        )
        assertTrue(FileManager.default.fileExists(atPath: micWAV.path), "WAV should remain retryable if queue persistence fails")
        assertFalse(
            FileManager.default.fileExists(atPath: failedAudioDirectory.appendingPathComponent("microphone.m4a").path),
            "failed persistence should not leave an untracked converted sibling"
        )
    }

    await runSuite("MeetingAudioStorageManager skips failed audio outside the archive") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let audioRoot = directory.appendingPathComponent("audio", isDirectory: true)
        let scratchDirectory = directory.appendingPathComponent("tmp", isDirectory: true)
        try? FileManager.default.createDirectory(at: scratchDirectory, withIntermediateDirectories: true)
        let scratchWAV = scratchDirectory.appendingPathComponent("microphone.wav")
        try! Data("wav".utf8).write(to: scratchWAV)

        var didUpdate = false
        let result = await MeetingAudioStorageManager.compressFailedTranscriptionAudio(
            candidates: [
                FailedMeetingAudioCompressionCandidate(
                    id: UUID(),
                    micAudioURL: scratchWAV,
                    systemAudioURL: nil
                )
            ],
            audioArchiveRoot: audioRoot,
            converter: FakeMeetingAudioConverter(),
            validator: FakeMeetingAudioValidator()
        ) { _ in
            didUpdate = true
            return true
        }

        assertEqual(
            result,
            FailedMeetingAudioCompressionResult(scannedEntries: 0, convertedFiles: 0, updatedEntries: 0),
            "scratch failed audio should stay out of retained-audio compression"
        )
        assertFalse(didUpdate, "scratch audio should not update the failed queue")
        assertTrue(FileManager.default.fileExists(atPath: scratchWAV.path), "scratch WAV should remain untouched")
    }

    await runSuite("MeetingAudioStorageManager promotes existing failed M4A without reconverting") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let audioRoot = directory.appendingPathComponent("audio", isDirectory: true)
        let failedAudioDirectory = makeFailedMeetingAudioDirectory(in: audioRoot)
        let micWAV = failedAudioDirectory.appendingPathComponent("microphone.wav")
        let micM4A = failedAudioDirectory.appendingPathComponent("microphone.m4a")
        try! Data("wav".utf8).write(to: micWAV)
        try! Data("m4a".utf8).write(to: micM4A)
        try! FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: micM4A.path)

        var updates = [FailedMeetingAudioCompressionUpdate]()
        let id = UUID()
        let result = await MeetingAudioStorageManager.compressFailedTranscriptionAudio(
            candidates: [
                FailedMeetingAudioCompressionCandidate(
                    id: id,
                    micAudioURL: micWAV,
                    systemAudioURL: nil
                )
            ],
            audioArchiveRoot: audioRoot,
            converter: FakeMeetingAudioConverter(shouldFail: true),
            validator: FakeMeetingAudioValidator()
        ) { update in
            updates.append(update)
            return true
        }

        assertEqual(
            result,
            FailedMeetingAudioCompressionResult(scannedEntries: 1, convertedFiles: 0, updatedEntries: 1),
            "existing usable failed M4A should update the queue without running conversion"
        )
        assertFalse(FileManager.default.fileExists(atPath: micWAV.path), "stale failed WAV should be removed after the queue points at M4A")
        assertTrue(FileManager.default.fileExists(atPath: micM4A.path), "existing failed M4A should remain available for retry")
        assertEqual(posixPermissions(at: micM4A), 0o600, "existing failed M4A should be tightened before promotion")
        assertEqual(updates.first?.id, id, "failed queue update should preserve the failed meeting id")
        assertEqual(updates.first?.micAudioURL.lastPathComponent, "microphone.m4a", "queue should point at the existing M4A")
    }

    await runSuite("MeetingAudioStorageManager tightens already-compressed failed audio without queue churn") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let audioRoot = directory.appendingPathComponent("audio", isDirectory: true)
        let failedAudioDirectory = makeFailedMeetingAudioDirectory(in: audioRoot)
        let micM4A = failedAudioDirectory.appendingPathComponent("microphone.m4a")
        try! Data("m4a".utf8).write(to: micM4A)
        try! FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: micM4A.path)

        var didUpdate = false
        let result = await MeetingAudioStorageManager.compressFailedTranscriptionAudio(
            candidates: [
                FailedMeetingAudioCompressionCandidate(
                    id: UUID(),
                    micAudioURL: micM4A,
                    systemAudioURL: nil
                )
            ],
            audioArchiveRoot: audioRoot,
            converter: FakeMeetingAudioConverter(shouldFail: true),
            validator: FakeMeetingAudioValidator()
        ) { _ in
            didUpdate = true
            return true
        }

        assertEqual(
            result,
            FailedMeetingAudioCompressionResult(scannedEntries: 1, convertedFiles: 0, updatedEntries: 0),
            "already-compressed failed audio should be scanned but not rewrite the queue"
        )
        assertFalse(didUpdate, "unchanged failed audio URLs should not persist a no-op queue update")
        assertEqual(posixPermissions(at: micM4A), 0o600, "already-compressed failed audio should still be owner-only")
    }

    await runSuite("MeetingAudioStorageManager keeps failed WAV when conversion output is unusable") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let audioRoot = directory.appendingPathComponent("audio", isDirectory: true)
        let failedAudioDirectory = makeFailedMeetingAudioDirectory(in: audioRoot)
        let micWAV = failedAudioDirectory.appendingPathComponent("microphone.wav")
        let micM4A = failedAudioDirectory.appendingPathComponent("microphone.m4a")
        try! Data("wav".utf8).write(to: micWAV)

        var didUpdate = false
        let result = await MeetingAudioStorageManager.compressFailedTranscriptionAudio(
            candidates: [
                FailedMeetingAudioCompressionCandidate(
                    id: UUID(),
                    micAudioURL: micWAV,
                    systemAudioURL: nil
                )
            ],
            audioArchiveRoot: audioRoot,
            converter: FakeMeetingAudioConverter(output: Data("bad".utf8)),
            validator: FakeMeetingAudioValidator()
        ) { _ in
            didUpdate = true
            return true
        }

        assertEqual(
            result,
            FailedMeetingAudioCompressionResult(scannedEntries: 1, convertedFiles: 0, updatedEntries: 0),
            "unusable failed-audio conversion output should not count or update the retry queue"
        )
        assertFalse(didUpdate, "bad conversion output should not persist a failed queue update")
        assertTrue(FileManager.default.fileExists(atPath: micWAV.path), "failed WAV should remain retryable after bad conversion output")
        assertFalse(FileManager.default.fileExists(atPath: micM4A.path), "bad temp output should not be promoted to final M4A")
    }

    await runSuite("MeetingAudioStorageManager skips symlinked failed audio payloads") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let audioRoot = directory.appendingPathComponent("audio", isDirectory: true)
        let failedAudioDirectory = makeFailedMeetingAudioDirectory(in: audioRoot)
        let externalWAV = directory.appendingPathComponent("external-microphone.wav")
        let symlinkedWAV = failedAudioDirectory.appendingPathComponent("microphone.wav")
        try! Data("wav".utf8).write(to: externalWAV)
        try! FileManager.default.createSymbolicLink(at: symlinkedWAV, withDestinationURL: externalWAV)

        var didUpdate = false
        let result = await MeetingAudioStorageManager.compressFailedTranscriptionAudio(
            candidates: [
                FailedMeetingAudioCompressionCandidate(
                    id: UUID(),
                    micAudioURL: symlinkedWAV,
                    systemAudioURL: nil
                )
            ],
            audioArchiveRoot: audioRoot,
            converter: FakeMeetingAudioConverter(),
            validator: FakeMeetingAudioValidator()
        ) { _ in
            didUpdate = true
            return true
        }

        assertEqual(
            result,
            FailedMeetingAudioCompressionResult(scannedEntries: 0, convertedFiles: 0, updatedEntries: 0),
            "symlinked failed audio should not be treated as archive-owned retry audio"
        )
        assertFalse(didUpdate, "symlinked failed audio should not update the retry queue")
        assertTrue(FileManager.default.fileExists(atPath: externalWAV.path), "symlink target should remain untouched")
        assertTrue(FileManager.default.fileExists(atPath: symlinkedWAV.path), "symlinked failed audio should remain untouched")
    }

    await runSuite("MeetingAudioStorageManager prunes old WAVs before backfill conversion") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let transcriptURL = try! makeTranscript(named: "Old WAV Call", in: directory, ageDays: 31)
        let audioDirectory = makeAudioDirectory(for: transcriptURL)
        let wavURL = audioDirectory.appendingPathComponent("recording.wav")
        try! Data("wav".utf8).write(to: wavURL)

        let result = await MeetingAudioStorageManager.processExistingRetainedAudio(
            in: directory,
            retentionWindow: .thirtyDays,
            now: Date(),
            converter: FakeMeetingAudioConverter(),
            validator: FakeMeetingAudioValidator()
        )

        assertEqual(
            result,
            MeetingAudioStorageMaintenanceResult(scannedDirectories: 0, convertedFiles: 0, prunedDirectories: 1),
            "old retained WAV audio should be deleted directly instead of compressed first"
        )
        assertFalse(FileManager.default.fileExists(atPath: audioDirectory.path), "old audio directory should be removed")
        assertTrue(FileManager.default.fileExists(atPath: transcriptURL.path), "old transcript should stay")
    }

    runSuite("Automatic meeting-audio deletion keeps a starred meeting's audio") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pair = try! makeStarRetentionPair(in: directory)

        let removed = MeetingAudioStorageManager.pruneRetainedAudio(
            in: directory,
            retentionWindow: .thirtyDays,
            now: Date()
        )

        assertEqual(removed, 1, "only the unstarred old meeting's audio is deleted")
        assertFalse(FileManager.default.fileExists(atPath: pair.plainAudio.path), "old unstarred audio is removed")
        assertTrue(FileManager.default.fileExists(atPath: pair.starredAudio.path), "old starred audio stays")
        assertTrue(FileManager.default.fileExists(atPath: pair.starredAudio.deletingLastPathComponent().path), "the starred audio folder stays")
    }

    await runSuite("The after-save sweep keeps a starred meeting's audio") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pair = try! makeStarRetentionPair(in: directory)

        await MeetingAudioStorageManager.processSavedTranscript(
            at: pair.plainTranscript,
            retentionWindow: .thirtyDays,
            now: Date(),
            converter: FakeMeetingAudioConverter(),
            validator: FakeMeetingAudioValidator(),
            playbackMixer: FakeMeetingAudioPlaybackMixer()
        )

        assertFalse(FileManager.default.fileExists(atPath: pair.plainAudio.path), "the folder sweep removes old unstarred audio")
        assertTrue(FileManager.default.fileExists(atPath: pair.starredAudio.path), "the folder sweep keeps old starred audio")
    }

    await runSuite("The launch sweep keeps a starred meeting's audio") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pair = try! makeStarRetentionPair(in: directory)

        let result = await MeetingAudioStorageManager.processExistingRetainedAudio(
            in: directory,
            retentionWindow: .thirtyDays,
            now: Date(),
            converter: FakeMeetingAudioConverter(),
            validator: FakeMeetingAudioValidator(),
            playbackMixer: FakeMeetingAudioPlaybackMixer()
        )

        assertEqual(result.prunedDirectories, 1, "only the unstarred meeting is pruned")
        assertFalse(FileManager.default.fileExists(atPath: pair.plainAudio.path), "old unstarred audio is removed")
        assertTrue(FileManager.default.fileExists(atPath: pair.starredAudio.path), "old starred audio stays")
    }

    runSuite("Removing a star puts the meeting's audio back under automatic deletion") {
        let directory = makeMeetingAudioStorageTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pair = try! makeStarRetentionPair(in: directory)

        _ = MeetingAudioStorageManager.pruneRetainedAudio(in: directory, retentionWindow: .thirtyDays, now: Date())
        assertTrue(FileManager.default.fileExists(atPath: pair.starredAudio.path), "starred audio survives the first sweep")

        let captureID = TranscriptFrontmatter.captureID(in: try! TranscriptFrontmatter.readValues(from: pair.starredTranscript)!)!
        try! MeetingStarFrontmatter.setStarred(false, transcriptAt: pair.starredTranscript,
            expectedCaptureID: captureID, authorizedDirectory: { directory })
        let removed = MeetingAudioStorageManager.pruneRetainedAudio(in: directory, retentionWindow: .thirtyDays, now: Date())

        assertEqual(removed, 1, "the unstarred meeting is pruned on the next sweep")
        assertFalse(FileManager.default.fileExists(atPath: pair.starredAudio.path), "its audio is removed once unstarred")
        assertTrue(FileManager.default.fileExists(atPath: pair.starredTranscript.path), "the transcript stays")
    }
}

/// Two 40-day-old meetings with retained mic audio, one of them starred.
private func makeStarRetentionPair(
    in directory: URL
) throws -> (plainTranscript: URL, plainAudio: URL, starredTranscript: URL, starredAudio: URL) {
    let plainTranscript = try makeTranscript(named: "Design Review", in: directory, ageDays: 40)
    let starredTranscript = try makeTranscript(named: "Quarterly Planning", in: directory, ageDays: 40, starred: true)
    let plainAudio = makeAudioDirectory(for: plainTranscript).appendingPathComponent("microphone.m4a")
    let starredAudio = makeAudioDirectory(for: starredTranscript).appendingPathComponent("microphone.m4a")
    try Data("m4a".utf8).write(to: plainAudio)
    try Data("m4a".utf8).write(to: starredAudio)
    return (plainTranscript, plainAudio, starredTranscript, starredAudio)
}

private struct FakeMeetingAudioConverter: MeetingAudioFileConverting {
    var shouldFail = false
    var output = Data("m4a".utf8)
    var cancelAfterWriting = false

    func convertWAVToM4A(sourceURL: URL, destinationURL: URL) async throws {
        if shouldFail {
            throw MeetingAudioStorageError.conversionFailed
        }
        try output.write(to: destinationURL)
        if cancelAfterWriting {
            withUnsafeCurrentTask { $0?.cancel() }
        }
    }
}

private struct FakeMeetingAudioPlaybackMixer: MeetingAudioPlaybackMixing {
    var shouldFail = false
    var expectedMicrophoneLastPathComponent: String?
    var expectedSystemLastPathComponent: String?
    var cancelAfterWriting = false

    func createPlaybackWAV(
        microphoneURL: URL,
        systemURL: URL,
        destinationURL: URL,
        fileManager: FileManager
    ) async throws {
        if shouldFail {
            throw MeetingAudioStorageError.conversionFailed
        }
        if let expectedMicrophoneLastPathComponent {
            assertEqual(
                microphoneURL.lastPathComponent,
                expectedMicrophoneLastPathComponent,
                "playback mixer should receive the selected microphone file"
            )
        }
        if let expectedSystemLastPathComponent {
            assertEqual(
                systemURL.lastPathComponent,
                expectedSystemLastPathComponent,
                "playback mixer should receive the selected system audio file"
            )
        }
        try Data("m4a".utf8).write(to: destinationURL)
        if cancelAfterWriting {
            withUnsafeCurrentTask { $0?.cancel() }
        }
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

private struct FakeMeetingAudioValidator: MeetingAudioFileValidating {
    func isCompleteReplacement(at url: URL, for sourceURL: URL, fileManager: FileManager) -> Bool {
        isUsableAudioFile(at: url, fileManager: fileManager)
    }

    func isUsableAudioFile(at url: URL, fileManager: FileManager) -> Bool {
        guard fileManager.fileExists(atPath: url.path) else { return false }
        return (try? Data(contentsOf: url)) == Data("m4a".utf8)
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

private func makeTranscript(named name: String, in directory: URL, ageDays: Int, starred: Bool = false) throws -> URL {
    let url = directory.appendingPathComponent(name).appendingPathExtension("md")
    let date = Calendar.current.date(byAdding: .day, value: -ageDays, to: Date())!
    let dateText = transcriptDateFormatter.string(from: date)
    let timeText = transcriptTimeFormatter.string(from: date)
    let starLine = starred ? "\nstarred: true" : ""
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
    system_utterances: "0"\(starLine)
    ---

    ## Full Transcript

    **[00:00] [Mic/You]**
    Test transcript body.
    """.write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    return url
}

private func posixPermissions(at url: URL) -> Int? {
    let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
    return (attributes?[.posixPermissions] as? NSNumber)?.intValue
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
    try writeFloatWAV(channels: [samples], to: url, sampleRate: sampleRate)
}

private func writeFloatWAV(channels: [[Float]], to url: URL, sampleRate: Double = 48_000) throws {
    let frameCount = channels.first?.count ?? 0
    precondition(!channels.isEmpty && channels.allSatisfy { $0.count == frameCount })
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

private func readFloatWAVSamples(from url: URL, channel: Int = 0) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    guard let buffer = AVAudioPCMBuffer(
        pcmFormat: file.processingFormat,
        frameCapacity: AVAudioFrameCount(file.length)
    ) else {
        throw MeetingAudioStorageError.mixBufferAllocationFailed
    }
    try file.read(into: buffer)
    guard let data = buffer.floatChannelData?[channel] else { return [] }
    return Array(UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
}
