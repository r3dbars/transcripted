import Darwin
import Foundation
import Synchronization
#if !TRANSCRIPTEDCLI_WITH_TRANSCRIPTION && canImport(TranscriptedCore)
import TranscriptedCore
#endif

/// Cohere Labs' Transcribe 2 models (Nano 456M and 2B), run by the bundled
/// transcribe.cpp runtime over 16 kHz mono samples the existing recorders
/// already make (dictation's mic graph, meeting tracks, imported files), so it
/// never opens an input device (unchanged when AirPods or another Bluetooth
/// headset is the default input). The actor owns one native session at a time
/// and runs loads, inference and unloading serially on its own queue, so a
/// long decode never holds a cooperative-pool thread and switching variants
/// always closes the previous native engine before opening the next.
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
        case unavailable(CohereModelVariant)
        case invalidAudio
        case decode(CohereModelVariant)
        case installInProgress(CohereModelVariant)
        case unsupportedLanguage(CohereModelVariant)
        case inUse(CohereModelVariant)

        var errorDescription: String? {
            switch self {
            case .unavailable(let variant):
                "\(variant.modelChoice.title) could not load."
            case .installInProgress(let variant):
                "A \(variant.modelChoice.title) download is already in progress."
            case .invalidAudio:
                "The audio contains invalid samples."
            case .decode(let variant):
                "\(variant.modelChoice.title) failed to transcribe this audio."
            case .unsupportedLanguage(let variant):
                "\(variant.modelChoice.title) can't transcribe the selected language."
            case .inUse(let variant):
                "\(variant.modelChoice.title) is in use. Pick another Voice model, or wait for transcription to finish."
            }
        }
    }

    static let nanoAsset = PinnedModelAsset(
        identifier: "cohere-nano",
        repository: "handy-computer/cohere-transcribe-2.0-nano-gguf",
        revision: "e964315c3683c5c767418452ccce0819f455ac11",
        fileName: "cohere-transcribe-2.0-nano-Q8_0.gguf",
        expectedBytes: 527_797_280,
        sha256: "2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89"
    )

    static let transcribe2BAsset = PinnedModelAsset(
        identifier: "cohere-transcribe-2b",
        repository: "handy-computer/cohere-transcribe-2.0-gguf",
        revision: "c5ee570b152bafdede71a08da15a10526d889209",
        fileName: "cohere-transcribe-2.0-Q8_0.gguf",
        expectedBytes: 2_352_361_856,
        sha256: "5541edf296d1c2eac72aa299d653ad750dc1161c8986e1a3df560c3f1507d9ca"
    )

    static func asset(for variant: CohereModelVariant) -> PinnedModelAsset {
        switch variant {
        case .nano: return nanoAsset
        case .transcribe2B: return transcribe2BAsset
        }
    }

    private let queue = DispatchSerialQueue(label: "com.transcripted.cohere-nano", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let stores: [CohereModelVariant: PinnedModelStore]
    private var loadedSession: (variant: CohereModelVariant, session: Session)?
    #if !TRANSCRIPTEDCLI_WITH_TRANSCRIPTION
    /// Prepares in flight per variant. Removal of a variant waits until none is
    /// running for that variant.
    private var preparesInFlight: [CohereModelVariant: Int] = [:]
    /// Bumped off the actor, synchronously, whenever a variant is picked,
    /// claimed or asked to load. A removal checked on the main actor and then
    /// queued behind other work here only deletes if none of that happened.
    private nonisolated let useEpochs = Mutex<[CohereModelVariant: UInt64]>([:])
    #endif

    init() {
        let root = FileManager.default.transcriptedAppSupportRootURL
        var map: [CohereModelVariant: PinnedModelStore] = [:]
        for variant in CohereModelVariant.allCases {
            let asset = Self.asset(for: variant)
            let folder = root.appendingPathComponent("cache/\(variant.cacheFolderName)", isDirectory: true)
            map[variant] = PinnedModelStore(
                asset: asset, rootDirectory: folder, modelDirectory: folder, modelFileName: asset.fileName
            )
        }
        stores = map
    }

    private nonisolated func store(for variant: CohereModelVariant) -> PinnedModelStore {
        // Every variant is populated in init() from CaseIterable.
        stores[variant]!
    }

    /// The full pinned file is on disk. Cheap (a size check); the hash runs
    /// when the model loads.
    nonisolated func isDownloaded(_ variant: CohereModelVariant) -> Bool {
        store(for: variant).isInstalled
    }

    #if TRANSCRIPTEDCLI_WITH_TRANSCRIPTION
    func loadInstalled(_ variant: CohereModelVariant) throws {
        _ = try residentSession(for: variant)
    }
    #else
    /// Model plus any partial download.
    nonisolated func bytesOnDisk(_ variant: CohereModelVariant) -> Int64 {
        store(for: variant).bytesOnDisk
    }

    /// Marks `variant` wanted, before any hop onto the actor.
    nonisolated func noteUse(of variant: CohereModelVariant) {
        useEpochs.withLock { $0[variant, default: 0] &+= 1 }
    }

    nonisolated func useEpoch(of variant: CohereModelVariant) -> UInt64 {
        useEpochs.withLock { $0[variant, default: 0] }
    }

    /// Loads the verified model, downloading it first when it's missing or
    /// failed its integrity check. Cancelling keeps the partial download so
    /// the next attempt resumes.
    func prepare(
        variant: CohereModelVariant,
        progress: @escaping @Sendable (_ received: Int64, _ total: Int64) -> Void
    ) async throws {
        try Task.checkCancellation()
        if loadedSession?.variant == variant { return }
        preparesInFlight[variant, default: 0] += 1
        defer { preparesInFlight[variant, default: 1] -= 1 }

        let store = store(for: variant)
        try checkManagedFolder(for: variant)
        if store.isInstalled {
            do {
                _ = try residentSession(for: variant)
                return
            } catch let error as PinnedModelFailure where error == .invalidModel || error == .checksumMismatch {
                // The store removed the file that failed its check. Download fresh bytes.
            }
        }
        try Task.checkCancellation()
        loadedSession = nil
        removeStaleLoadLinks(for: variant)
        guard variant.hasRoomToDownload(remainingBytes: store.remainingBytes, freeBytes: store.freeDiskSpace) else {
            throw PinnedModelFailure.insufficientDiskSpace
        }
        try await store.download(progress: progress)
        try Task.checkCancellation()
        _ = try residentSession(for: variant)
    }

    /// Closes the loaded native session. Passing a variant only unloads when
    /// that variant is the one currently resident, so an abandoned load for
    /// one variant can never evict a newer variant's session.
    func unload(variant: CohereModelVariant? = nil) {
        if let variant, loadedSession?.variant != variant { return }
        loadedSession = nil
    }

    /// `expectedUseEpoch` is `useEpoch(of:)` read when the caller decided the
    /// variant was unused; picking, claiming or loading it since then keeps
    /// the files. Returns the bytes actually freed (0 when nothing was there).
    @discardableResult
    func removeDownload(variant: CohereModelVariant, expectedUseEpoch: UInt64? = nil) throws -> Int64 {
        guard preparesInFlight[variant, default: 0] == 0 else { throw Failure.installInProgress(variant) }
        if let expectedUseEpoch, useEpoch(of: variant) != expectedUseEpoch {
            throw Failure.inUse(variant)
        }
        try checkManagedFolder(for: variant)
        if loadedSession?.variant == variant {
            loadedSession = nil
        }
        let store = store(for: variant)
        return try ModelCacheInventory.bytesFreed(in: store.modelDirectory) {
            try store.remove()
            removeStaleLoadLinks(for: variant)
        }
    }

    #endif

    /// `residentSession` gives the native loader a `.load-<UUID>` hard link
    /// and removes it when the load returns. A crash or force quit mid-load
    /// leaves the link, which keeps the weights' disk space after the model
    /// is removed or replaced. Links to the current model file cost nothing
    /// and may belong to another copy of the app that is loading right now,
    /// so only links to some other (removed or replaced) file go.
    private func removeStaleLoadLinks(for variant: CohereModelVariant) {
        let store = store(for: variant)
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: store.modelDirectory.path) else { return }
        var current = stat()
        let hasCurrent = lstat(store.modelURL.path, &current) == 0
        for name in names where name.hasPrefix(".load-") {
            let link = store.modelDirectory.appendingPathComponent(name, isDirectory: false)
            var info = stat()
            guard lstat(link.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { continue }
            if hasCurrent, info.st_dev == current.st_dev, info.st_ino == current.st_ino { continue }
            try? fileManager.removeItem(at: link)
        }
    }

    /// `languageCode` nil lets the model detect the language. Throws
    /// `CancellationError` when the calling task is cancelled mid-decode.
    func transcribe(
        _ samples: [Float],
        variant: CohereModelVariant,
        style: TranscriptStyle,
        languageCode: String?
    ) async throws -> Transcription {
        try Task.checkCancellation()
        guard samples.allSatisfy(\.isFinite) else { throw Failure.invalidAudio }
        // Like Whisper, an encoder-decoder can write text for room tone,
        // breaths or a boosted silent track. Audio with no voiced run gets none.
        guard WhisperVoicedSpeechGate.hasVoicedSpeech(samples) else {
            return Transcription(text: "", partialReason: nil)
        }
        let session = try residentSession(for: variant)
        // Clear any stop request left from an earlier run before this one can
        // be cancelled; a cancel that lands from here on stops this run.
        session.resetCancel()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try session.run(samples, variant: variant, style: style, languageCode: languageCode)
        } onCancel: {
            session.cancel()
        }
    }

    private func residentSession(for variant: CohereModelVariant) throws -> Session {
        if let loadedSession, loadedSession.variant == variant { return loadedSession.session }
        // Close any other variant's native session first so bridge.c's single
        // active_engine slot is released before opening the new weights.
        loadedSession = nil
        try checkManagedFolder(for: variant)
        let store = store(for: variant)
        // The native API opens a GGUF several times, so it cannot use macOS's
        // shared-offset /dev/fd path. Give it a stable hard link to the exact
        // verified inode while it loads. The loaded model owns its mapping.
        let weights = try store.openVerifiedModel()
        defer { try? weights.close() }
        #if !TRANSCRIPTEDCLI_WITH_TRANSCRIPTION
        removeStaleLoadLinks(for: variant)
        #endif
        let staged = store.modelDirectory.appendingPathComponent(".load-" + UUID().uuidString)
        try FileManager.default.linkItem(at: store.modelURL, to: staged)
        defer { try? FileManager.default.removeItem(at: staged) }
        var verifiedFile = stat()
        var stagedFile = stat()
        guard fstat(weights.fileDescriptor, &verifiedFile) == 0,
              lstat(staged.path, &stagedFile) == 0,
              stagedFile.st_dev == verifiedFile.st_dev, stagedFile.st_ino == verifiedFile.st_ino
        else { throw Failure.unavailable(variant) }
        let next = try Session(weights: staged, variant: variant)
        loadedSession = (variant, next)
        return next
    }

    private func checkManagedFolder(for variant: CohereModelVariant) throws {
        let root = FileManager.default.transcriptedAppSupportRootURL.resolvingSymlinksInPath()
        let expected = root.appendingPathComponent("cache/\(variant.cacheFolderName)").standardizedFileURL
        guard store(for: variant).modelDirectory.resolvingSymlinksInPath().standardizedFileURL.path == expected.path else {
            throw Failure.unavailable(variant)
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

        init(weights: URL, variant: CohereModelVariant) throws {
            #if TRANSCRIPTEDCLI_WITH_TRANSCRIPTION
            // A packaged helper uses only its own sibling library. A standalone
            // CLI can use the runtime from the system installation.
            let contents = CLIModelPaths.containingAppContents()
                ?? URL(fileURLWithPath: "/Applications/Transcripted.app/Contents")
            let helpers = contents.appendingPathComponent("Helpers")
            #else
            let helpers = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers", isDirectory: true)
            #endif
            guard let library = dlopen(helpers.appendingPathComponent("libTranscriptedCohereNano.dylib").path,
                                       RTLD_NOW | RTLD_LOCAL | RTLD_NODELETE)
            else { throw Failure.unavailable(variant) }

            guard let openSymbol = dlsym(library, "transcripted_cohere_nano_open"),
                  let runSymbol = dlsym(library, "transcripted_cohere_nano_run"),
                  let closeSymbol = dlsym(library, "transcripted_cohere_nano_close"),
                  let cancelSymbol = dlsym(library, "transcripted_cohere_nano_cancel"),
                  let resetCancelSymbol = dlsym(library, "transcripted_cohere_nano_reset_cancel"),
                  let engine = weights.path.withCString({ unsafeBitCast(openSymbol, to: Open.self)($0) })
            else {
                dlclose(library)
                throw Failure.unavailable(variant)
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

        func run(
            _ samples: [Float],
            variant: CohereModelVariant,
            style: TranscriptStyle,
            languageCode: String?
        ) throws -> Transcription {
            var status: Int32 = 0
            let result: UnsafeMutablePointer<CChar>? = try samples.withUnsafeBufferPointer { buffer in
                guard let address = buffer.baseAddress, let count = Int32(exactly: buffer.count) else {
                    throw Failure.decode(variant)
                }
                if let languageCode {
                    return languageCode.withCString { runFunction(engine, address, count, style.rawValue, $0, &status) }
                }
                return runFunction(engine, address, count, style.rawValue, nil, &status)
            }
            guard let result else {
                switch status {
                case Self.statusAborted: throw CancellationError()
                case Self.statusUnsupportedLanguage: throw Failure.unsupportedLanguage(variant)
                default: throw Failure.decode(variant)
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
