import ArgumentParser
import Foundation

#if TRANSCRIPTEDCLI_WITH_TRANSCRIPTION && canImport(FluidAudio)
import FluidAudio
#endif

struct Transcribe: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Transcribe audio or video files with a local speech model."
    )

    @Argument(help: "Audio or video files to transcribe (WAV, MP3, M4A, AAC, AIFF, CAF, MP4, MOV, M4V, ...).")
    var mediaPaths: [String]

    @Option(name: .long, help: CLISpeechSelection.help)
    var model: String?

    @Option(name: .long, help: "Use a staged Parakeet TDT v3 or Parakeet Ultra folder instead of the app selection.")
    var modelsDir: String?

    @Flag(name: .long, help: "Kept for compatibility. Speech models must already be installed.")
    var noDownload: Bool = false

    @Flag(name: .long, help: "Output JSON with text, segments, and timing metadata instead of plain text.")
    var json: Bool = false

    @Flag(name: .long, help: "Output SubRip subtitles (SRT) instead of plain text.")
    var srt: Bool = false

    @Option(name: .shortAndLong, help: "Output file path (single input only). Prints to stdout if omitted.")
    var output: String?

    @Option(name: .long, help: "Output directory; writes one <input-stem>.<txt|json|srt> per input file.")
    var outputDir: String?

    func validate() throws {
        if let model { _ = try CLISpeechSelection.parse(model) }
        if let modelsDir, modelsDir.isEmpty {
            throw ValidationError("--models-dir cannot be empty.")
        }
        guard !mediaPaths.isEmpty else {
            throw ValidationError("Provide at least one audio or video file to transcribe.")
        }
        if output != nil, mediaPaths.count > 1 {
            throw ValidationError("--output supports a single input file. Use --output-dir for multiple files.")
        }
        if output != nil, outputDir != nil {
            throw ValidationError("Use either --output or --output-dir, not both.")
        }
        if srt, mediaPaths.count > 1, outputDir == nil {
            throw ValidationError("SRT output for multiple files needs --output-dir so each file gets its own subtitle track.")
        }
    }

    func run() async throws {
        #if TRANSCRIPTEDCLI_WITH_TRANSCRIPTION && canImport(FluidAudio)
        let format = try TranscribeOutputFormat.resolve(json: json, srt: srt)

        let fileManager = FileManager.default
        let mediaURLs: [URL] = try mediaPaths.map { path in
            let url = URL(fileURLWithPath: path).standardizedFileURL
            guard fileManager.fileExists(atPath: url.path) else {
                throw ValidationError("Media file not found: \(path)")
            }
            return url
        }

        let stdout = try CLIInferenceStandardOutput()
        defer { stdout.restore() }
        let selection = try CLISpeechSelection.resolve(override: model, modelsDir: modelsDir)
        let engine = try await CLISpeechEngine.load(selection, log: Self.logProgress)

        var batchOutputURLs: [URL]?
        if let outputDir {
            let url = URL(fileURLWithPath: outputDir, isDirectory: true).standardizedFileURL
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            batchOutputURLs = TranscribeOutputBuilder.outputURLs(
                for: mediaURLs,
                outputDirectory: url,
                format: format
            )
        }

        // One file failing (an undecodable .webm, say) must not throw away the
        // ones that finished: keep going, print what worked, then exit nonzero.
        let outcome = try await CLIBatchFiles.runEach(mediaURLs, onFailure: { index, error in
            guard mediaURLs.count > 1 else { return }
            Self.logProgress("Failed: \(mediaURLs[index].lastPathComponent): \(Self.message(for: error))")
        }) { index, mediaURL -> TranscribeFileOutput? in
            if mediaURLs.count > 1 {
                Self.logProgress("[\(index + 1)/\(mediaURLs.count)] \(mediaURL.lastPathComponent)")
            }

            Self.logProgress("Decoding \(mediaURL.lastPathComponent)...")
            let decoded = try await TranscribeMediaLoader.loadSamples(from: mediaURL)

            Self.logProgress("Transcribing \(mediaURL.lastPathComponent) (\(Self.formattedDuration(decoded.durationSeconds)))...")
            let startedAt = Date()
            let result = try await engine.transcribe(decoded.samples)
            let elapsed = Date().timeIntervalSince(startedAt)

            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                Self.logProgress("Warning: no speech detected in \(mediaURL.lastPathComponent)")
            }

            let fileOutput = TranscribeFileOutput(
                file: mediaURL.path,
                text: text,
                durationSeconds: decoded.durationSeconds,
                processingSeconds: elapsed,
                speedFactor: elapsed > 0 ? decoded.durationSeconds / elapsed : 0,
                confidence: result.confidence,
                segments: result.segments
            )

            Self.logProgress("Done: \(Self.formattedDuration(decoded.durationSeconds)) of audio in \(String(format: "%.1f", elapsed))s")

            let rendered: String
            switch format {
            case .text:
                rendered = text + "\n"
            case .srt:
                rendered = TranscribeOutputBuilder.srt(from: result.segments)
            case .json:
                rendered = String(
                    data: try TranscribeOutputBuilder.encodeJSON([fileOutput]),
                    encoding: .utf8
                )! + "\n"
            }

            if let output {
                let outputURL = URL(fileURLWithPath: output).standardizedFileURL
                try Data(rendered.utf8).write(to: outputURL)
                Self.logProgress("Wrote \(outputURL.path)")
            } else if let batchOutputURLs {
                let outputURL = batchOutputURLs[index]
                try Data(rendered.utf8).write(to: outputURL)
                Self.logProgress("Wrote \(outputURL.path)")
            } else {
                switch format {
                case .json:
                    // Accumulate so multiple inputs print one valid JSON document.
                    return fileOutput
                case .text:
                    if mediaURLs.count > 1 {
                        try stdout.write(Data("## \(mediaURL.lastPathComponent)\n".utf8))
                    }
                    try stdout.write(Data(rendered.utf8))
                    if mediaURLs.count > 1, index < mediaURLs.count - 1 {
                        try stdout.write(Data("\n".utf8))
                    }
                case .srt:
                    try stdout.write(Data(rendered.utf8))
                }
            }
            return nil
        }

        if format == .json, output == nil, batchOutputURLs == nil,
           let data = try TranscribeOutputBuilder.stdoutJSON(
               outcome.outputs.compactMap { $0 },
               inputCount: mediaURLs.count
           ) {
            try stdout.write(data + Data("\n".utf8))
        }
        if let failure = outcome.failures.first {
            // A single input reads exactly as before: its own error.
            if mediaURLs.count == 1 { throw failure.error }
            throw CLIBatchFiles.SomeFilesFailed(failed: outcome.failures.count, total: mediaURLs.count)
        }
        #else
        throw ValidationError("Local transcription dependencies are unavailable. Run `bash build-deps.sh` from the repo root, then rebuild with `TRANSCRIPTEDCLI_ENABLE_TRANSCRIPTION=1`.")
        #endif
    }

    private static func logProgress(_ message: String) {
        FileHandle.standardError.write(Data("\(message)\n".utf8))
    }

    private static func formattedDuration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

#if TRANSCRIPTEDCLI_WITH_TRANSCRIPTION && canImport(FluidAudio)
enum TranscribeModelResolver {
    static let bundledModelSubpath = "parakeet-models/parakeet-tdt-0.6b-v3"

    /// FluidAudio resolves a canonical sibling even when given a renamed
    /// folder. Test the exact directory we will load, including legacy caches.
    static func complete(at directory: URL) -> Bool {
        ParakeetLocalModelPolicy.loadedFileNames.allSatisfy {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
    }

    static func loadManager(modelsDir: String?, log: (String) -> Void) async throws -> AsrManager {
        let candidates: [URL]
        if let modelsDir {
            candidates = [URL(fileURLWithPath: modelsDir, isDirectory: true).standardizedFileURL]
        } else {
            let cache = AsrModels.defaultCacheDirectory(for: .v3)
            let legacy = cache.deletingLastPathComponent().appendingPathComponent(cache.lastPathComponent + "-coreml")
            candidates = CLIModelPaths.bundledResourceDirectories().map {
                $0.appendingPathComponent(bundledModelSubpath, isDirectory: true)
            } + [cache, legacy]
        }
        guard let directory = candidates.first(where: {
            complete(at: $0) && !CLISpeechSelection.hasUltraMarker($0.path)
        }) else { throw CLISpeechSelection.missing(.parakeetTDTv3) }

        log("Loading Parakeet models from \(directory.path)")
        // Load the exact files, with no recovery that might delete a staged
        // folder or replace it with a download.
        let models: AsrModels
        do {
            models = try await ParakeetLocalModelLoader.load(from: directory)
        } catch {
            throw ValidationError("Could not load Parakeet TDT V3. Check the local model files or reinstall it in Transcripted.")
        }
        let manager = AsrManager()
        try await manager.loadModels(models)
        return manager
    }
}
#endif
