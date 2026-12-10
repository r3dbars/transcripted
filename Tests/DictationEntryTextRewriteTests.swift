// DictationEntryTextRewriteTests.swift
// Transcribe again replaces one saved dictation's text and nothing else.

import AVFoundation
import Foundation

func testDictationEntryTextRewrite() async {
    let morning = rewriteTestSection(
        time: "9:15 AM",
        title: "first note from the morning",
        entryID: "dictation-20260407-091500-000-aaaa",
        captured: "2026-04-07T13:15:00.000Z",
        app: "Slack",
        bundle: "com.tinyspeck.slackmacgap",
        delivery: "pasted",
        words: 5,
        characters: 27,
        audio: nil,
        body: "first note from the morning"
    )
    let target = rewriteTestSection(
        time: "11:02 AM",
        title: "um so the thing is we",
        entryID: "dictation-20260407-110200-000-bbbb",
        captured: "2026-04-07T15:02:00.000Z",
        app: "Claude",
        bundle: "com.anthropic.claudefordesktop",
        delivery: "copied",
        words: 9,
        characters: 44,
        audio: "audio/0b7c8f3e-7a3c-4d0e-9a51-2f0c6d1a9e11.m4a",
        body: "um so the thing is we should\nmerge it tonight"
    )
    let evening = rewriteTestSection(
        time: "4:45 PM",
        title: "second note from the afternoon",
        entryID: "dictation-20260407-164500-000-cccc",
        captured: "2026-04-07T20:45:00.000Z",
        app: "Mail",
        bundle: nil,
        delivery: "failed",
        words: 5,
        characters: 30,
        audio: nil,
        body: "second note from the afternoon"
    )
    let header = """
    ---
    title: "Dictations for April 7, 2026"
    date: 2026-04-07
    capture_type: dictation_day
    format_version: 1
    ---

    # Dictations for April 7, 2026
    """
    let dayFile = [header, morning, target, evening].joined(separator: "\n\n") + "\n"
    let createdAt = Date(timeIntervalSince1970: 1_775_574_120)

    runSuite("Transcribe again rewrites only the target entry's title, counts, and text") {
        guard let result = try? DictationEntryTextRewrite.rewrite(
            dayFile: dayFile,
            entryID: "dictation-20260407-110200-000-bbbb",
            newText: "  So the thing is, we should merge it tonight.\n",
            createdAt: createdAt
        ) else {
            assertTrue(false, "rewrite should succeed for a known Entry ID")
            return
        }
        let expectedTarget = rewriteTestSection(
            time: "11:02 AM",
            title: "So the thing is, we should merge",
            entryID: "dictation-20260407-110200-000-bbbb",
            captured: "2026-04-07T15:02:00.000Z",
            app: "Claude",
            bundle: "com.anthropic.claudefordesktop",
            delivery: "copied",
            words: 9,
            characters: 44,
            audio: "audio/0b7c8f3e-7a3c-4d0e-9a51-2f0c6d1a9e11.m4a",
            body: "So the thing is, we should merge it tonight."
        )
        let expected = [header, morning, expectedTarget, evening].joined(separator: "\n\n") + "\n"
        assertEqual(result.content, expected, "the day file should differ only in the target section")
        assertEqual(result.wordCount, 9, "word count should be recounted")
        assertEqual(result.characterCount, 44, "character count should be recounted from the trimmed text")
        assertEqual(result.title, "So the thing is, we should merge", "title should come from the new text")
    }

    runSuite("Transcribe again keeps the last entry's trailing newline and other sections byte-identical") {
        guard let result = try? DictationEntryTextRewrite.rewrite(
            dayFile: dayFile,
            entryID: "dictation-20260407-164500-000-cccc",
            newText: "Second note, from the afternoon.",
            createdAt: createdAt
        ) else {
            assertTrue(false, "rewrite should succeed for the last entry")
            return
        }
        assertTrue(result.content.hasPrefix([header, morning, target].joined(separator: "\n\n") + "\n\n"),
                   "everything before the last entry should be untouched")
        assertTrue(result.content.hasSuffix("Characters: 32\n\nSecond note, from the afternoon.\n"),
                   "the last entry should end with its new text and the file's final newline")
    }

    runSuite("Transcribe again with an unknown Entry ID or empty text changes nothing") {
        do {
            _ = try DictationEntryTextRewrite.rewrite(
                dayFile: dayFile, entryID: "dictation-missing", newText: "hello there", createdAt: createdAt
            )
            assertTrue(false, "unknown Entry ID should throw")
        } catch {
            assertEqual(error as? DictationEntryTextRewrite.RewriteError, .entryNotFound, "unknown Entry ID is entryNotFound")
        }
        do {
            _ = try DictationEntryTextRewrite.rewrite(
                dayFile: dayFile, entryID: "dictation-20260407-110200-000-bbbb", newText: " \n ", createdAt: createdAt
            )
            assertTrue(false, "empty text should throw")
        } catch {
            assertEqual(error as? DictationEntryTextRewrite.RewriteError, .emptyText, "blank text is emptyText")
        }
    }

    await runSuite("Store rewrite saves the new text and reads back with the same entry metadata") {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("dictation-rewrite-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let url = root.appendingPathComponent("Dictations_2026-04-07.md")
        try? dayFile.write(to: url, atomically: true, encoding: .utf8)

        let before = DictationTranscriptStore.recentSavedDictations(limit: 10, directory: root)
        guard let original = before.first(where: { $0.entryID == "dictation-20260407-110200-000-bbbb" }) else {
            assertTrue(false, "fixture entry should parse")
            return
        }

        do {
            try DictationTranscriptStore.replaceEntryText(
                entryID: "dictation-20260407-110200-000-bbbb",
                in: url,
                with: "We should merge it tonight.",
                createdAt: original.createdAt
            )
        } catch {
            assertTrue(false, "store rewrite should succeed: \(error)")
        }

        let after = DictationTranscriptStore.recentSavedDictations(limit: 10, directory: root)
        let rewritten = after.first(where: { $0.entryID == "dictation-20260407-110200-000-bbbb" })
        assertEqual(rewritten?.text, "We should merge it tonight.", "the entry should read back with the new text")
        assertEqual(rewritten?.createdAt, original.createdAt, "Captured time stays")
        assertEqual(rewritten?.sourceAppName, "Claude", "source app stays")
        assertEqual(rewritten?.sourceAppBundleID, "com.anthropic.claudefordesktop", "bundle ID stays")
        assertEqual(rewritten?.delivery, .copied, "delivery stays")
        assertEqual(rewritten?.audioRelativePath, original.audioRelativePath, "Audio line stays")
        assertEqual(
            after.filter { $0.entryID != "dictation-20260407-110200-000-bbbb" }.map(\.text).sorted(),
            before.filter { $0.entryID != "dictation-20260407-110200-000-bbbb" }.map(\.text).sorted(),
            "other entries read back unchanged"
        )

        let unchanged = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        do {
            try DictationTranscriptStore.replaceEntryText(
                entryID: "dictation-missing", in: url, with: "anything", createdAt: original.createdAt
            )
            assertTrue(false, "unknown Entry ID should throw from the store")
        } catch {
            assertEqual(error as? DictationEntryTextRewrite.RewriteError, .entryNotFound, "store reports entryNotFound")
        }
        assertEqual((try? String(contentsOf: url, encoding: .utf8)) ?? "", unchanged, "a failed rewrite leaves the file alone")
    }

    await runSuite("Transcribe again keeps the old text when the model hears nothing, and cleans fillers like a live take") {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("dictation-retranscribe-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let url = root.appendingPathComponent("Dictations_2026-04-07.md")
        try? dayFile.write(to: url, atomically: true, encoding: .utf8)
        guard let entry = DictationTranscriptStore.recentSavedDictations(limit: 10, directory: root)
            .first(where: { $0.entryID == "dictation-20260407-110200-000-bbbb" }) else {
            assertTrue(false, "fixture entry should parse")
            return
        }
        let audio = root.appendingPathComponent("audio.m4a")

        do {
            _ = try await DictationRetranscription.run(
                entry: entry, audioURL: audio, cleanupEnabled: true,
                loadSamples: { _ in [0.1, 0.2, 0.3] },
                transcribe: { _ in "   " }
            )
            assertTrue(false, "no words should throw")
        } catch {
            assertEqual(error as? DictationRetranscription.Failure, .noWords, "silence is noWords")
        }
        assertEqual((try? String(contentsOf: url, encoding: .utf8)) ?? "", dayFile, "silence leaves the day file alone")

        do {
            _ = try await DictationRetranscription.run(
                entry: entry, audioURL: audio, cleanupEnabled: true,
                loadSamples: { _ in throw CocoaError(.fileReadCorruptFile) },
                transcribe: { _ in "never called" }
            )
            assertTrue(false, "unreadable audio should throw")
        } catch {
            assertEqual(error as? DictationRetranscription.Failure, .unreadableAudio, "a bad file is unreadableAudio")
        }

        var heardSamples: [Float] = []
        do {
            _ = try await DictationRetranscription.run(
                entry: entry, audioURL: audio, cleanupEnabled: true,
                loadSamples: { _ in [0.1, 0.2, 0.3] },
                transcribe: { samples in
                    heardSamples = samples
                    return "Um, we should merge it tonight."
                }
            )
        } catch {
            assertTrue(false, "a heard take should save: \(error)")
        }
        assertEqual(heardSamples, [0.1, 0.2, 0.3], "the transcriber gets the decoded samples")
        let saved = DictationTranscriptStore.recentSavedDictations(limit: 10, directory: root)
            .first(where: { $0.entryID == "dictation-20260407-110200-000-bbbb" })
        assertEqual(saved?.text, DictationFillerCleanupPolicy.clean("Um, we should merge it tonight.").text,
                    "filler cleanup runs the same way as a live take")
        assertFalse(saved?.text.hasPrefix("Um") ?? true, "the filler should be gone")
    }

    await runSuite("Transcribe again refuses entries without an Entry ID") {
        let legacy = SavedDictationEntry(
            url: URL(fileURLWithPath: "/nonexistent/Dictations_2020-01-01.md"),
            entryID: nil,
            title: "old",
            text: "old text",
            createdAt: createdAt,
            delivery: .pasted,
            sourceAppName: "Notes",
            sourceAppBundleID: nil
        )
        do {
            _ = try await DictationRetranscription.run(
                entry: legacy, audioURL: URL(fileURLWithPath: "/nonexistent/a.m4a"), cleanupEnabled: false,
                loadSamples: { _ in [0.1] },
                transcribe: { _ in "new text" }
            )
            assertTrue(false, "legacy entry should throw")
        } catch {
            assertEqual(error as? DictationRetranscription.Failure, .missingEntryID, "no Entry ID means no target")
        }
    }

    runSuite("Transcribe again reads a cut-off recording up to where its audio ends") {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("retranscribe-cutoff-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        // A CAF whose header still promises every frame after the end of the
        // file was lost. 16 kHz reads straight through; 48 kHz goes through
        // the converter. Both must stop cleanly where the audio stops.
        let written = 200_000
        let kept = 130_000
        for sampleRate in [16_000.0, 48_000.0] {
            let whole = folder.appendingPathComponent("whole-\(Int(sampleRate)).caf")
            let cut = folder.appendingPathComponent("cut-\(Int(sampleRate)).caf")
            guard writeRetranscriptionTestTone(to: whole, sampleRate: sampleRate, frames: written),
                  let bytes = try? Data(contentsOf: whole) else {
                return assertTrue(false, "test tone written at \(sampleRate) Hz")
            }
            let headerBytes = bytes.count - written * 2
            try? bytes.prefix(headerBytes + kept * 2).write(to: cut)

            let full = (try? DictationRetranscription.loadSamples16k(from: whole)) ?? []
            do {
                let samples = try DictationRetranscription.loadSamples16k(from: cut)
                let expected = Int(Double(kept) * 16_000 / sampleRate)
                if sampleRate == 16_000 {
                    assertEqual(samples.count, kept, "a 16 kHz cut-off file yields every frame it still holds")
                    assertEqual(samples, Array(full.prefix(kept)), "and the same samples as the whole file")
                } else {
                    assertTrue(abs(samples.count - expected) <= 2_048,
                               "a resampled cut-off file yields about its remaining length (\(samples.count) vs \(expected))")
                    let compared = min(samples.count, expected) - 2_048
                    assertTrue(compared > 0 && samples.prefix(compared).elementsEqual(full.prefix(compared)) { abs($0 - $1) < 1e-4 },
                               "and matches the whole file up to the cut")
                }
            } catch {
                assertTrue(false, "a cut-off \(Int(sampleRate)) Hz file still decodes: \(error)")
            }
        }
    }

    runSuite("Transcribe again reads a cut-off recording even when every read past its audio fails") {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("retranscribe-cutoff-strict-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        // macOS 26 doesn't give a short read at the cut: a read that runs
        // past the audio fails with no error detail. The reader below does
        // that, so the promise is checked on every macOS.
        let written = 200_000
        let kept = 130_000
        for sampleRate in [16_000.0, 48_000.0] {
            let whole = folder.appendingPathComponent("whole-\(Int(sampleRate)).caf")
            let cut = folder.appendingPathComponent("cut-\(Int(sampleRate)).caf")
            guard writeRetranscriptionTestTone(to: whole, sampleRate: sampleRate, frames: written),
                  let bytes = try? Data(contentsOf: whole),
                  let full = try? DictationRetranscription.loadSamples16k(from: whole) else {
                return assertTrue(false, "test tone written and read at \(sampleRate) Hz")
            }
            try? bytes.prefix(bytes.count - (written - kept) * 2).write(to: cut)

            // The frames really on disk are counted from the data, not the header.
            let wholeFile = try? AVAudioFile(forReading: whole)
            let cutFile = try? AVAudioFile(forReading: cut)
            assertEqual(wholeFile.flatMap(DictationRetranscription.pcmFramesOnDisk), AVAudioFramePosition(written),
                        "a whole \(Int(sampleRate)) Hz file holds every frame its header promises")
            assertEqual(cutFile?.length, AVAudioFramePosition(written), "the cut file's header still promises every frame")
            assertEqual(cutFile.flatMap(DictationRetranscription.pcmFramesOnDisk), AVAudioFramePosition(kept),
                        "a cut \(Int(sampleRate)) Hz file holds only the frames before the cut")

            // Some reads fail at the cut even after delivering every frame up to it.
            for failsAtCut in [false, true] {
                guard let reader = try? CutOffStrictFrameReader(
                    url: whole, availableFrames: AVAudioFramePosition(kept), failsAtCut: failsAtCut) else {
                    return assertTrue(false, "strict reader opens at \(sampleRate) Hz")
                }
                do {
                    let samples = try DictationRetranscription.loadSamples16k(
                        reading: reader, framesOnDisk: AVAudioFramePosition(kept))
                    if sampleRate == 16_000 {
                        assertEqual(samples.count, kept, "a strict 16 kHz cut-off file yields every frame it still holds")
                        assertEqual(samples, Array(full.prefix(kept)), "and the same samples as the whole file")
                    } else {
                        let expected = Int(Double(kept) * 16_000 / sampleRate)
                        assertTrue(abs(samples.count - expected) <= 2_048,
                                   "a strict resampled cut-off file yields about its remaining length (\(samples.count) vs \(expected))")
                        let compared = min(samples.count, expected) - 2_048
                        assertTrue(compared > 0 && samples.prefix(compared).elementsEqual(full.prefix(compared)) { abs($0 - $1) < 1e-4 },
                                   "and matches the whole file up to the cut")
                    }
                } catch {
                    assertTrue(false, "a strict cut-off \(Int(sampleRate)) Hz file still decodes (fails at cut: \(failsAtCut)): \(error)")
                }
            }
        }
    }

    runSuite("Transcribe again fails a take that breaks partway instead of saving its opening words") {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("retranscribe-broken-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        for sampleRate in [16_000.0, 48_000.0] {
            let whole = folder.appendingPathComponent("whole-\(Int(sampleRate)).caf")
            guard writeRetranscriptionTestTone(to: whole, sampleRate: sampleRate, frames: 200_000) else {
                return assertTrue(false, "test tone written at \(sampleRate) Hz")
            }
            // Where the frames on disk can't be counted (compressed audio), a
            // read that fails partway, with or without error detail, isn't
            // proof of a cut. Nothing may come back to replace the saved text.
            let failures: [(String, Error)] = [
                ("no detail", CutOffStrictFrameReader.noDetailFailure),
                ("an I/O error", NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))),
            ]
            for (label, failure) in failures {
                guard let broken = try? CutOffStrictFrameReader(url: whole, availableFrames: 130_000, failure: failure) else {
                    return assertTrue(false, "broken reader opens at \(Int(sampleRate)) Hz")
                }
                let partial = try? DictationRetranscription.loadSamples16k(reading: broken, framesOnDisk: nil)
                assertTrue(partial == nil,
                           "a \(Int(sampleRate)) Hz read failing partway with \(label) throws (got \(partial?.count ?? 0) samples)")
            }

            guard let empty = try? CutOffStrictFrameReader(url: whole, availableFrames: 0) else {
                return assertTrue(false, "empty reader opens at \(Int(sampleRate)) Hz")
            }
            let unreadable = (try? DictationRetranscription.loadSamples16k(reading: empty, framesOnDisk: nil)) == nil
            assertTrue(unreadable, "a file whose first frame can't be read throws at \(Int(sampleRate)) Hz")
        }
    }
}

/// Reads a real file but fails any read that runs past `availableFrames`
/// (with no error detail unless told otherwise) and leaves the read position
/// moved, the way a cut-off file behaves on macOS 26.
private final class CutOffStrictFrameReader: DictationRetranscription.FrameReader {
    /// What Swift throws when an Objective-C call returns NO without an
    /// error (it prints as "nilError"), as a read past the cut does on macOS 26.
    static let noDetailFailure = NSError(domain: "Foundation._GenericObjCError", code: 0)

    private let file: AVAudioFile
    private let availableFrames: AVAudioFramePosition
    private let failure: Error
    /// Also fail the read that ends exactly at the cut, after filling it.
    private let failsAtCut: Bool

    init(
        url: URL,
        availableFrames: AVAudioFramePosition,
        failure: Error = CutOffStrictFrameReader.noDetailFailure,
        failsAtCut: Bool = false
    ) throws {
        file = try AVAudioFile(forReading: url)
        self.availableFrames = availableFrames
        self.failure = failure
        self.failsAtCut = failsAtCut
    }

    var processingFormat: AVAudioFormat { file.processingFormat }
    var length: AVAudioFramePosition { file.length }
    var framePosition: AVAudioFramePosition {
        get { file.framePosition }
        set { file.framePosition = newValue }
    }

    func read(into buffer: AVAudioPCMBuffer, frameCount frames: AVAudioFrameCount) throws {
        let start = file.framePosition
        guard start + AVAudioFramePosition(frames) <= availableFrames else {
            file.framePosition = min(start + AVAudioFramePosition(frames), file.length)
            buffer.frameLength = 0
            throw failure
        }
        try file.read(into: buffer, frameCount: frames)
        if failsAtCut && start + AVAudioFramePosition(frames) == availableFrames { throw failure }
    }
}

/// Writes a 16-bit mono sine tone as CAF, the PCM data running to the end of
/// the file. Returns false if AVFoundation refused.
private func writeRetranscriptionTestTone(to url: URL, sampleRate: Double, frames: Int) -> Bool {
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
    ]
    do {
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frames)),
              let channel = buffer.floatChannelData?[0] else { return false }
        buffer.frameLength = AVAudioFrameCount(frames)
        for index in 0..<frames { channel[index] = Float(sin(Double(index) * 0.05) * 0.5) }
        try file.write(from: buffer)
        return true
    } catch {
        return false
    }
}

private func rewriteTestSection(
    time: String,
    title: String,
    entryID: String,
    captured: String,
    app: String,
    bundle: String?,
    delivery: String,
    words: Int,
    characters: Int,
    audio: String?,
    body: String
) -> String {
    var lines = [
        "## \(time) - \(title)",
        "",
        "Entry ID: `\(entryID)`",
        "Captured: \(captured)",
        "Source app: \(app)",
    ]
    if let bundle { lines.append("Bundle ID: `\(bundle)`") }
    lines.append("Delivery: \(delivery)")
    lines.append("Words: \(words)")
    lines.append("Characters: \(characters)")
    if let audio { lines.append("Audio: `\(audio)`") }
    lines.append("")
    lines.append(body)
    return lines.joined(separator: "\n")
}
