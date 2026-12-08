import Darwin
import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

/// Cohere Labs' Transcribe 2.0 Nano, run by the bundled transcribe.cpp
/// runtime over 16 kHz mono samples the existing recorders already make
/// (dictation's mic graph, meeting tracks, imported files), so it never opens
/// an input device. The actor owns one native session and runs loads,
/// inference and unloading one at a time on its own queue, so a long decode
/// never holds a cooperative-pool thread.
actor CohereNanoEngine {
    static let shared = CohereNanoEngine()

    enum TranscriptStyle: Int32, Sendable {
        /// Every word as spoken. Meetings and imports use it, like the other models.
        case verbatim = 1
        /// Drops fillers and false starts. Dictation uses it when cleanup is on.
        case clean = 2
    }

    /// Why a run stopped before the model finished. The text up to there is
    /// kept, like the other models' best effort, rather than failing a whole
    /// meeting over one segment.
    enum PartialReason: String, Sendable {
        case truncated, repetition
    }

    struct Transcription: Sendable {
        let text: String
        let partialReason: PartialReason?
    }

    enum Failure: LocalizedError, Equatable {
        case unavailable, invalidAudio, decode, installInProgress, unsupportedLanguage, inUse

        var errorDescription: String? {
            switch self {
            case .unavailable: "Cohere Nano could not load."
            case .installInProgress: "A Cohere Nano download is already in progress."
            case .invalidAudio: "The audio contains invalid samples."
            case .decode: "Cohere Nano failed to transcribe this audio."
            case .unsupportedLanguage: "Cohere Nano can't transcribe the selected language."
            case .inUse: "Cohere Nano is in use. Pick another Voice model, or wait for transcription to finish."
            }
        }
    }

    static let asset = PinnedModelAsset(
        identifier: "cohere-nano",
        repository: "handy-computer/cohere-transcribe-2.0-nano-gguf",
        revision: "e964315c3683c5c767418452ccce0819f455ac11",
        fileName: "cohere-transcribe-2.0-nano-Q8_0.gguf",
        expectedBytes: 527_797_280,
        sha256: "2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89"
    )

    private let queue = DispatchSerialQueue(label: "com.transcripted.cohere-nano", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let store: PinnedModelStore
    private var session: Session?
    /// Prepares in flight. They queue on the store's download gate rather
    /// than fail each other; removal waits until none is running.
    private var preparesInFlight = 0

    init() {
        let folder = FileManager.default.transcriptedAppSupportRootURL
            .appendingPathComponent("cache/cohere-nano", isDirectory: true)
        store = PinnedModelStore(
            asset: Self.asset, rootDirectory: folder, modelDirectory: folder, modelFileName: Self.asset.fileName
        )
    }

    /// The full pinned file is on disk. Cheap (a size check); the hash runs
    /// when the model loads.
    nonisolated var isDownloaded: Bool { store.isInstalled }

    /// Model plus any partial download.
    nonisolated var bytesOnDisk: Int64 { store.bytesOnDisk }

    var isLoaded: Bool { session != nil }

    /// Loads the verified model, downloading it first when it's missing or
    /// failed its integrity check. Cancelling keeps the partial download so
    /// the next attempt resumes.
    func prepare(progress: @escaping @Sendable (_ received: Int64, _ total: Int64) -> Void) async throws {
        if session != nil { return }
        preparesInFlight += 1
        defer { preparesInFlight -= 1 }

        try checkManagedFolder()
        if store.isInstalled {
            do {
                _ = try residentSession()
                return
            } catch let error as PinnedModelFailure where error == .invalidModel || error == .checksumMismatch {
                // The store removed the file that failed its check. Download fresh bytes.
            }
        }
        session = nil
        try await store.download(progress: progress)
        try Task.checkCancellation()
        _ = try residentSession()
    }

    func unload() {
        session = nil
    }

    func removeDownload() throws {
        guard preparesInFlight == 0 else { throw Failure.installInProgress }
        try checkManagedFolder()
        session = nil
        try store.remove()
    }

    /// `languageCode` nil lets the model detect the language. Throws
    /// `CancellationError` when the calling task is cancelled mid-decode.
    func transcribe(_ samples: [Float], style: TranscriptStyle, languageCode: String?) async throws -> Transcription {
        try Task.checkCancellation()
        guard samples.allSatisfy(\.isFinite) else { throw Failure.invalidAudio }
        // Like Whisper, an encoder-decoder can write text for room tone,
        // breaths or a boosted silent track. Audio with no voiced run gets none.
        guard WhisperVoicedSpeechGate.hasVoicedSpeech(samples) else {
            return Transcription(text: "", partialReason: nil)
        }
        let session = try residentSession()
        // Clear any stop request left from an earlier run before this one can
        // be cancelled; a cancel that lands from here on stops this run.
        session.resetCancel()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try session.run(samples, style: style, languageCode: languageCode)
        } onCancel: {
            session.cancel()
        }
    }

    private func residentSession() throws -> Session {
        if let session { return session }
        try checkManagedFolder()
        // The native API opens a GGUF several times, so it cannot use macOS's
        // shared-offset /dev/fd path. Give it a stable hard link to the exact
        // verified inode while it loads. The loaded model owns its mapping.
        let weights = try store.openVerifiedModel()
        defer { try? weights.close() }
        let staged = store.modelDirectory.appendingPathComponent(".load-" + UUID().uuidString)
        try FileManager.default.linkItem(at: store.modelURL, to: staged)
        defer { try? FileManager.default.removeItem(at: staged) }
        var verifiedFile = stat()
        var stagedFile = stat()
        guard fstat(weights.fileDescriptor, &verifiedFile) == 0,
              lstat(staged.path, &stagedFile) == 0,
              stagedFile.st_dev == verifiedFile.st_dev, stagedFile.st_ino == verifiedFile.st_ino
        else { throw Failure.unavailable }
        let next = try Session(weights: staged)
        session = next
        return next
    }

    private func checkManagedFolder() throws {
        let root = FileManager.default.transcriptedAppSupportRootURL.resolvingSymlinksInPath()
        let expected = root.appendingPathComponent("cache/cohere-nano").standardizedFileURL
        guard store.modelDirectory.resolvingSymlinksInPath().standardizedFileURL.path == expected.path else {
            throw Failure.unavailable
        }
    }

    /// One open native engine. Only the actor runs it; `cancel` is the one
    /// call that may come from another thread, and it only sets a flag.
    private final class Session: @unchecked Sendable {
        typealias Open = @convention(c) (UnsafePointer<CChar>) -> OpaquePointer?
        typealias Run = @convention(c) (
            OpaquePointer, UnsafePointer<Float>, Int32, Int32, UnsafePointer<CChar>?, UnsafeMutablePointer<Int32>
        ) -> UnsafeMutablePointer<CChar>?
        typealias Signal = @convention(c) (OpaquePointer) -> Void

        // transcribe_status values from the pinned transcribe.h.
        private static let statusUnsupportedLanguage: Int32 = 10
        private static let statusAborted: Int32 = 13
        private static let statusOutputTruncated: Int32 = 18
        private static let statusOutputRepetition: Int32 = 19

        private let library: UnsafeMutableRawPointer
        private let engine: OpaquePointer
        private let runFunction: Run
        private let closeFunction: Signal
        private let cancelFunction: Signal
        private let resetCancelFunction: Signal

        init(weights: URL) throws {
            let helpers = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers", isDirectory: true)
            guard let library = dlopen(helpers.appendingPathComponent("libTranscriptedCohereNano.dylib").path,
                                       RTLD_NOW | RTLD_LOCAL | RTLD_NODELETE)
            else { throw Failure.unavailable }

            guard let openSymbol = dlsym(library, "transcripted_cohere_nano_open"),
                  let runSymbol = dlsym(library, "transcripted_cohere_nano_run"),
                  let closeSymbol = dlsym(library, "transcripted_cohere_nano_close"),
                  let cancelSymbol = dlsym(library, "transcripted_cohere_nano_cancel"),
                  let resetCancelSymbol = dlsym(library, "transcripted_cohere_nano_reset_cancel"),
                  let engine = weights.path.withCString({ unsafeBitCast(openSymbol, to: Open.self)($0) })
            else {
                dlclose(library)
                throw Failure.unavailable
            }

            self.library = library
            self.engine = engine
            runFunction = unsafeBitCast(runSymbol, to: Run.self)
            closeFunction = unsafeBitCast(closeSymbol, to: Signal.self)
            cancelFunction = unsafeBitCast(cancelSymbol, to: Signal.self)
            resetCancelFunction = unsafeBitCast(resetCancelSymbol, to: Signal.self)
        }

        deinit {
            closeFunction(engine)
            dlclose(library)
        }

        func cancel() { cancelFunction(engine) }

        func resetCancel() { resetCancelFunction(engine) }

        func run(_ samples: [Float], style: TranscriptStyle, languageCode: String?) throws -> Transcription {
            var status: Int32 = 0
            let result: UnsafeMutablePointer<CChar>? = try samples.withUnsafeBufferPointer { buffer in
                guard let address = buffer.baseAddress, let count = Int32(exactly: buffer.count) else {
                    throw Failure.decode
                }
                if let languageCode {
                    return languageCode.withCString { runFunction(engine, address, count, style.rawValue, $0, &status) }
                }
                return runFunction(engine, address, count, style.rawValue, nil, &status)
            }
            guard let result else {
                switch status {
                case Self.statusAborted: throw CancellationError()
                case Self.statusUnsupportedLanguage: throw Failure.unsupportedLanguage
                default: throw Failure.decode
                }
            }
            defer { free(result) }
            let partialReason: PartialReason? = switch status {
            case Self.statusOutputTruncated: .truncated
            case Self.statusOutputRepetition: .repetition
            default: nil
            }
            return Transcription(text: String(cString: result), partialReason: partialReason)
        }
    }
}
