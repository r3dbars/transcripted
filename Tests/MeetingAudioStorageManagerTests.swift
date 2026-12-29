import AVFoundation
import Foundation

func testMeetingAudioStorageManager() async {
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
