import Combine
import Darwin
import Foundation
import FluidAudio
import TranscriptedCore

// A Core-only import host. It never constructs Audio/AVAudioEngine, loads a
// model, starts an app, or uses a default failed-queue, database, stats or capture path.
@MainActor
private final class SyntheticSpeech: SpeechToTextEngine {
    nonisolated let objectWillChange = ObservableObjectPublisher()
    var isReady = true
    var calls = 0
    var usesRepresentativeLanguageSamples: Bool { false }
    // Simulated supported-engine metadata only; no Parakeet model is loaded.
    var transcriptionEngineDescriptor: SpeechTranscriptionEngineDescriptor { .parakeetLocal }
    func initialize() async { isReady = true }
    func transcribeSegment(samples: [Float], source: AudioSource) async throws -> String {
        calls += 1
        if ProcessInfo.processInfo.environment["TRANSCRIPTED_IMPORTED_SMOKE_FAIL_STT"] == "1" {
            throw NSError(domain: "SyntheticImportedAudioSmoke", code: 1)
        }
        return "The imported recording should save as one searchable meeting note."
    }
    func cleanup() { isReady = false }
}

@MainActor
private final class SyntheticDiarizer: DiarizationEngine {
    nonisolated let objectWillChange = ObservableObjectPublisher()
    var isReady = true
    var calls = 0
    func initialize() async { isReady = true }
    private func segments() -> [SpeakerSegment] {
        calls += 1
        return [.init(speakerId: 1, startTime: 0, endTime: 3,
                      embedding: Array(repeating: 0.42, count: 256), qualityScore: 0.95)]
    }
    func diarizeOffline(samples: [Float], sampleRate: Int) async throws -> [SpeakerSegment] { segments() }
    func diarizeOffline(audioURL: URL) async throws -> [SpeakerSegment] { segments() }
    func cleanup() { isReady = false }
}

private final class InMemoryStats: StatsStore {
    private let lock = NSLock()
    private var sessions: [RecordingMetadata] = []
    func recordSession(_ metadata: RecordingMetadata) {
        lock.lock(); defer { lock.unlock() }
        sessions.append(metadata)
    }
    func getTotalRecordingsCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        return sessions.count
    }
    func getRecordings(from startDate: Date, to endDate: Date) -> [RecordingMetadata] {
        lock.lock(); defer { lock.unlock() }
        return sessions.filter { $0.date >= startDate && $0.date <= endDate }
    }
    func recordingExists(transcriptPath: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return sessions.contains { $0.transcriptPath == transcriptPath }
    }
}

@main
private enum ImportedAudioArtifactSmoke {
    @MainActor
    static func main() async {
        setenv("TRANSCRIPTED_DISABLE_FILE_LOGGER", "1", 1)
        setenv("TRANSCRIPTED_DISABLE_RUNTIME_DIAGNOSTICS", "1", 1)
        // A hang guard, not a performance assertion. Every write below is
        // confined to a fresh smoke-owned evidence root, even on failure.
        DispatchQueue.global().asyncAfter(deadline: .now() + 120) {
            fputs("BLOCKED: Core imported-audio smoke did not finish.\n", stderr)
            exit(3)
        }
        do {
            try await run()
            print("[imported-audio] OK - import saved one system-only meeting and kept the source audio byte-identical")
        } catch {
            fputs("[imported-audio] FAILED: \(error)\n", stderr)
            exit(1)
        }
    }

    @MainActor
    private static func run() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.count == 2, args[0] == "--parent" else { throw failure("usage: --parent <owned directory>") }
        let parent = URL(fileURLWithPath: args[1], isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        let root = parent.appendingPathComponent("transcripted-imported-audio-smoke-" + UUID().uuidString, isDirectory: true)
        let source = root.appendingPathComponent("source/Imported Partner Brief.wav")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writeSyntheticWAV(to: source)
        try await produceAndCheck(root: root, source: source)
        // Only remove the root this run created, and only after every check passed.
        guard root.deletingLastPathComponent() == parent,
              root.lastPathComponent.hasPrefix("transcripted-imported-audio-smoke-") else { return }
        try FileManager.default.removeItem(at: root)
    }

    @MainActor
    private static func produceAndCheck(root: URL, source: URL) async throws {
        let paths = CoreStoragePaths(
            transcripts: root.appendingPathComponent("captures/meetings", isDirectory: true),
            speakerDB: root.appendingPathComponent("state/speakers.sqlite"),
            statsDB: root.appendingPathComponent("state/unused-stats.sqlite"),
            failedQueue: root.appendingPathComponent("state/failed.json"),
            speakerClips: root.appendingPathComponent("state/clips", isDirectory: true),
            audioCaptures: root.appendingPathComponent("scratch", isDirectory: true),
            logs: root.appendingPathComponent("logs", isDirectory: true)
        )
        for directory in [paths.transcripts, paths.speakerClips, paths.audioCaptures] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let scratch = paths.audioCaptures.appendingPathComponent("imported.wav")
        try FileManager.default.copyItem(at: source, to: scratch)
        let speech = SyntheticSpeech()
        let diarizer = SyntheticDiarizer()
        let failed = FailedTranscriptionManager(paths: paths)
        let speakers = SpeakerDatabase(path: paths.speakerDB.path, adoptCanonicalModelIdentity: false)
        let retention = paths.transcripts.appendingPathComponent("audio", isDirectory: true)
        let manager = TranscriptionTaskManager(
            failedTranscriptionManager: failed,
            speechToText: speech,
            diarization: diarizer,
            speakerStore: speakers,
            speakerClipsDirectory: paths.speakerClips,
            cleanupDirectories: [paths.audioCaptures, paths.speakerClips],
            retainedAudioDirectory: retention,
            transcriptDirectoryProvider: { paths.transcripts },
            transcriptFormatOptionsProvider: { TranscriptFormatOptions(audioSources: [.systemAudio]) },
            statsStore: InMemoryStats(),
            notifier: nil
        )
        manager.startImportedTranscription(
            audioURL: scratch,
            outputFolder: paths.transcripts,
            meetingTitle: "Imported Partner Brief",
            recordingDate: Date(timeIntervalSince1970: 1_782_144_900)
        )
        while manager.activeCount > 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        guard speech.calls > 0, diarizer.calls > 0 else { throw failure("synthetic engines were not called") }
        guard failed.failedTranscriptions.isEmpty, manager.lastFailureDiagnosticMessage == nil else {
            throw failure("import landed in the failed queue")
        }
        guard let transcript = manager.lastSavedTranscriptURL else { throw failure("no transcript saved") }
        guard transcript.deletingLastPathComponent().standardizedFileURL == paths.transcripts.standardizedFileURL else {
            throw failure("transcript saved outside the meetings folder")
        }

        // Retained audio sits beside the note under audio/<stem>_audio/ and is the source, byte for byte.
        let retained = retention.appendingPathComponent(transcript.deletingPathExtension().lastPathComponent + "_audio")
            .appendingPathComponent("recording.wav")
        guard FileManager.default.fileExists(atPath: retained.path) else { throw failure("retained audio missing") }
        guard try Data(contentsOf: source) == Data(contentsOf: retained) else {
            throw failure("retained audio differs from the imported source")
        }

        // Saved Markdown contract: a system-only meeting with one utterance and an imported_at stamp.
        let markdown = try String(contentsOf: transcript, encoding: .utf8)
        let frontmatter = try frontmatterValues(markdown)
        try expect(frontmatter["capture_type"], "meeting", "capture_type")
        try expect(frontmatter["sources"], "[system_audio]", "sources")
        try expect(frontmatter["mic_utterances"], "0", "mic_utterances")
        try expect(frontmatter["system_utterances"], "1", "system_utterances")
        guard let importedAt = frontmatter["imported_at"], !importedAt.isEmpty else { throw failure("imported_at missing") }
        guard markdown.contains("The imported recording should save as one searchable meeting note.") else {
            throw failure("transcript body lost the utterance text")
        }
    }

    private static func frontmatterValues(_ markdown: String) throws -> [String: String] {
        let lines = markdown.components(separatedBy: "\n")
        guard lines.first == "---", let close = lines.dropFirst().firstIndex(of: "---") else {
            throw failure("saved meeting has no frontmatter")
        }
        var values: [String: String] = [:]
        for line in lines[1..<close] where !line.hasPrefix(" ") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 { value = String(value.dropFirst().dropLast()) }
            values[String(line[..<colon])] = value
        }
        return values
    }

    private static func expect(_ actual: String?, _ expected: String, _ key: String) throws {
        guard actual == expected else { throw failure("\(key): expected \(expected), got \(actual ?? "nil")") }
    }

    private static func writeSyntheticWAV(to url: URL) throws {
        let sampleRate = 16_000
        let sampleCount = sampleRate * 3
        func le<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        var pcm = Data(capacity: sampleCount * 2)
        for index in 0..<sampleCount {
            let phase = Double(index) / Double(sampleRate)
            pcm.append(le(Int16((sin(phase * 2 * Double.pi * 440) * 8_000).rounded())))
        }
        var data = Data("RIFF".utf8)
        data.append(le(UInt32(36 + pcm.count)))
        data.append(Data("WAVEfmt ".utf8))
        data.append(le(UInt32(16))); data.append(le(UInt16(1))); data.append(le(UInt16(1)))
        data.append(le(UInt32(sampleRate))); data.append(le(UInt32(sampleRate * 2)))
        data.append(le(UInt16(2))); data.append(le(UInt16(16)))
        data.append(Data("data".utf8))
        data.append(le(UInt32(pcm.count)))
        data.append(pcm)
        try data.write(to: url, options: .atomic)
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "SyntheticImportedAudioSmoke", code: 2, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
