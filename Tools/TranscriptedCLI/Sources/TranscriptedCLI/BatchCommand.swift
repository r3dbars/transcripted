import ArgumentParser
import Foundation

#if TRANSCRIPTEDCLI_WITH_DIARIZATION && canImport(FluidAudio)
import FluidAudio
#if TRANSCRIPTEDCLI_WITH_MEETING_IMPORT && canImport(TranscriptedCore)
import TranscriptedCore
#endif

struct Batch: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Run offline diarization on all audio files in a directory."
    )

    @Argument(help: "Directory containing audio files.")
    var audioDir: String

    @Option(name: .long, help: "Path to a pyannote OfflineDiarizerConfig JSON file. Selects pyannote; --diarization-engine pyannote is not required. Cannot be combined with --diarization-engine nemotron.")
    var config: String?

    @Option(name: .long, help: "Path to directory containing diarization models.")
    var modelsDir: String?

    @Option(name: .long, help: "Diarization engine: app (default; follows the app's Nemotron unless changed), nemotron, or pyannote.")
    var diarizationEngine = "app"

    @Option(name: .long, help: "Output directory for RTTM files. Defaults to audio directory.")
    var outputDir: String?

    @Option(name: .long, help: "Audio file extension to process.")
    var ext: String = "m4a"

    mutating func validate() throws {
        guard CLIDiarization.engineChoices.contains(diarizationEngine) else {
            throw ValidationError("--diarization-engine must be " + CLIDiarization.engineChoices.joined(separator: ", ") + ".")
        }
        try CLIDiarization.rejectConflictingConfig(choice: diarizationEngine, hasConfig: config != nil)
    }

    func run() async throws {
        let dirURL = URL(fileURLWithPath: audioDir)
        let outDirURL = URL(fileURLWithPath: outputDir ?? audioDir)

        // Find audio files
        let audioFiles = try CLIBatchFiles.audioFiles(in: dirURL, ext: ext)

        guard !audioFiles.isEmpty else {
            throw ValidationError("No .\(CLIBatchFiles.normalizedExtension(ext)) files found in \(audioDir)")
        }

        // Create output directory if needed
        try FileManager.default.createDirectory(at: outDirURL, withIntermediateDirectories: true)

        var selection = try CLIDiarization.runnableEngine(
            choice: diarizationEngine,
            storedPreference: CLIDiarization.storedAppPreference()
        )
        let configSelection = try CLIDiarization.applyConfigSelection(
            choice: diarizationEngine, engine: selection.engine, hasConfig: config != nil
        )
        selection.engine = configSelection.engine
        if let note = configSelection.fallbackNote {
            selection.fallbackNote = note
        }
        CLIDiarization.writeFallbackNote(selection.fallbackNote)
        let engine = selection.engine
        if engine == "nemotron" {
            #if TRANSCRIPTEDCLI_WITH_MEETING_IMPORT && canImport(TranscriptedCore)
            try await runNemotron(audioFiles: audioFiles, outDirURL: outDirURL)
            return
            #else
            throw ValidationError("Nemotron diarization needs the meeting-import CLI shipped in Transcripted.app. Pass --diarization-engine pyannote, or rebuild with TRANSCRIPTEDCLI_ENABLE_MEETING_IMPORT=1.")
            #endif
        }

        // Load config
        let diarizerConfig: OfflineDiarizerConfig
        if let configPath = config {
            diarizerConfig = try ConfigLoader.load(from: configPath)
        } else {
            diarizerConfig = DiarizerCompatibility.legacyDefaultConfig
        }

        // Initialize diarizer once
        DiarizerCompatibility.keepUnpinnedDiarizerCaches()
        let manager = OfflineDiarizerManager(config: diarizerConfig)
        if let directory = CLIDiarizationModels.pyannoteLoadDirectory(modelsDir: modelsDir) {
            let models = try await OfflineDiarizerModels.load(from: directory)
            manager.initialize(models: models)
        } else {
            try await manager.prepareModels()
        }

        // Process each file
        let batchStart = Date()

        let outcome = try await CLIBatchFiles.runEach(audioFiles, onFailure: Self.reportFailure) { index, audioURL in
            let fileId = audioURL.deletingPathExtension().lastPathComponent
            let progress = "[\(index + 1)/\(audioFiles.count)]"

            FileHandle.standardError.write(Data("\(progress) \(audioURL.lastPathComponent)...".utf8))

            let fileStart = Date()
            let result = try await manager.process(audioURL)
            let fileElapsed = Date().timeIntervalSince(fileStart)

            let speakerIds = Set(result.segments.map { $0.speakerId })

            FileHandle.standardError.write(Data(" \(speakerIds.count) speakers, \(result.segments.count) segments, \(String(format: "%.1f", fileElapsed))s\n".utf8))

            // Write RTTM
            let rttmPath = outDirURL.appendingPathComponent("\(fileId).rttm").path
            try RTTMWriter.output(segments: result.segments, fileId: fileId, to: rttmPath)
        }

        let batchElapsed = Date().timeIntervalSince(batchStart)
        try finish(outcome, total: audioFiles.count, elapsed: batchElapsed, outputDir: outDirURL, engine: engine)
    }

    /// The progress line for a file has no newline yet; end it with the reason.
    private static func reportFailure(_ index: Int, _ error: Error) {
        FileHandle.standardError.write(Data(" failed: \(message(for: error))\n".utf8))
    }

    /// Prints the summary for every run, then exits nonzero if any file failed.
    private func finish(
        _ outcome: CLIBatchFiles.Outcome<Void>,
        total: Int,
        elapsed: TimeInterval,
        outputDir: URL,
        engine: String
    ) throws {
        writeSummary(
            fileCount: outcome.outputs.count,
            failedCount: outcome.failures.count,
            elapsed: elapsed,
            outputDir: outputDir,
            engine: engine
        )
        if !outcome.failures.isEmpty {
            throw CLIBatchFiles.SomeFilesFailed(failed: outcome.failures.count, total: total)
        }
    }

    private func writeSummary(fileCount: Int, failedCount: Int, elapsed: TimeInterval, outputDir: URL, engine: String) {
        let summary: [String: Any] = [
            "files_processed": fileCount,
            "files_failed": failedCount,
            "total_processing_seconds": (elapsed * 10).rounded() / 10,
            "output_dir": outputDir.path,
            "engine": engine,
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: summary,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) else { return }
        print(String(decoding: data, as: UTF8.self))
    }

    #if TRANSCRIPTEDCLI_WITH_MEETING_IMPORT && canImport(TranscriptedCore)
    private func runNemotron(audioFiles: [URL], outDirURL: URL) async throws {
        let ready = try await CLIDiarizationService.readyService(
            backend: .nemotron, modelsDir: modelsDir, choice: diarizationEngine
        )
        CLIDiarization.writeFallbackNote(ready.selection.fallbackNote)
        let service = ready.service
        let batchStart = Date()
        let outcome = try await CLIBatchFiles.runEach(audioFiles, onFailure: Self.reportFailure) { index, audioURL in
            let fileId = audioURL.deletingPathExtension().lastPathComponent
            let progress = "[\(index + 1)/\(audioFiles.count)]"
            FileHandle.standardError.write(Data("\(progress) \(audioURL.lastPathComponent)...".utf8))
            let fileStart = Date()
            let segments = try await CLIDiarizationService.segments(service: service, audioURL: audioURL)
            let fileElapsed = Date().timeIntervalSince(fileStart)
            let speakerIds = Set(segments.map(\.speakerId))
            FileHandle.standardError.write(Data(" \(speakerIds.count) speakers, \(segments.count) segments, \(String(format: "%.1f", fileElapsed))s\n".utf8))
            let rttmPath = outDirURL.appendingPathComponent("\(fileId).rttm").path
            try RTTMText.output(fileId: fileId, segments: CLIDiarizationService.rttmSegments(from: segments), to: rttmPath)
        }
        let batchElapsed = Date().timeIntervalSince(batchStart)
        await MainActor.run { service.cleanup() }
        try finish(
            outcome,
            total: audioFiles.count,
            elapsed: batchElapsed,
            outputDir: outDirURL,
            engine: ready.selection.engine
        )
    }
    #endif
}
#else
struct Batch: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Run offline diarization on all audio files in a directory."
    )

    @Argument(help: "Directory containing audio files.")
    var audioDir: String

    @Option(name: .long, help: "Path to a pyannote OfflineDiarizerConfig JSON file. Selects pyannote; --diarization-engine pyannote is not required. Cannot be combined with --diarization-engine nemotron.")
    var config: String?

    @Option(name: .long, help: "Path to directory containing diarization models.")
    var modelsDir: String?

    @Option(name: .long, help: "Diarization engine: app (default; follows the app's Nemotron unless changed), nemotron, or pyannote.")
    var diarizationEngine = "app"

    @Option(name: .long, help: "Output directory for RTTM files. Defaults to audio directory.")
    var outputDir: String?

    @Option(name: .long, help: "Audio file extension to process.")
    var ext: String = "m4a"

    mutating func validate() throws {
        guard CLIDiarization.engineChoices.contains(diarizationEngine) else {
            throw ValidationError("--diarization-engine must be " + CLIDiarization.engineChoices.joined(separator: ", ") + ".")
        }
        try CLIDiarization.rejectConflictingConfig(choice: diarizationEngine, hasConfig: config != nil)
    }

    func run() async throws {
        throw ValidationError("Offline diarization dependencies are unavailable. Run `bash build-deps.sh` from the repo root, then rebuild with `TRANSCRIPTEDCLI_ENABLE_DIARIZATION=1`.")
    }
}
#endif
