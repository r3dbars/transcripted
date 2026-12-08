import Foundation
import Synchronization
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

/// Main-actor state for Cohere Nano as a Voice model, shaped like
/// `WhisperEngine`'s: one deduplicated load (download first when needed)
/// with published progress, cancellation and unloading. `STTRouter` owns the
/// foreground and background-warmup leases; this only does what it's told.
@MainActor
final class CohereNanoModel: ObservableObject {
    @Published private(set) var modelDownloadState: ParakeetModelState
    private(set) var isLoaded = false

    private let engine: CohereNanoEngine
    private var initializationTask: Task<Void, Never>?
    /// The last release's unload. A new load waits for it, so it can't free
    /// the session that load just opened.
    private var pendingUnload: Task<Void, Never>?
    private var cachedUserLanguageHint: (code: String?, readAt: TimeInterval)?
    private var generation = SupersessionEpoch()

    init(engine: CohereNanoEngine = .shared) {
        self.engine = engine
        modelDownloadState = engine.isDownloaded ? .cached : .notLoaded
    }

    var isDownloaded: Bool { engine.isDownloaded }
    var bytesOnDisk: Int64 { engine.bytesOnDisk }

    func isReady() -> Bool { isLoaded && modelDownloadState.isReady }

    func initialize() async {
        if isReady() { return }
        if let initializationTask {
            await initializationTask.value
            return
        }
        let token = generation.begin()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.load(token)
        }
        initializationTask = task
        await task.value
        if generation.finishIfCurrent(token) {
            initializationTask = nil
        }
    }

    /// Stops a download or load in progress. A partial download stays for
    /// next time.
    func cancel() {
        generation.invalidate()
        initializationTask?.cancel()
        initializationTask = nil
        if !isLoaded {
            modelDownloadState = engine.isDownloaded ? .cached : .notLoaded
        }
    }

    /// Frees the native session (Nano is no longer the model in use).
    func release() {
        cancel()
        isLoaded = false
        modelDownloadState = engine.isDownloaded ? .cached : .notLoaded
        let engine = engine
        let previous = pendingUnload
        pendingUnload = Task {
            await previous?.value
            await engine.unload()
        }
    }

    /// Deletes the downloaded weights. Only offered while Nano isn't the
    /// selected Voice model.
    func removeDownload() async throws {
        let inFlight = initializationTask
        release()
        // A cancelled download unwinds before its files can be removed.
        await inFlight?.value
        try await engine.removeDownload()
        modelDownloadState = engine.isDownloaded ? .cached : .notLoaded
    }

    func transcribe(
        _ samples: [Float],
        style: CohereNanoEngine.TranscriptStyle,
        languageCode: String?
    ) async throws -> String {
        let result = try await engine.transcribe(samples, style: style, languageCode: languageCode)
        if let reason = result.partialReason {
            // Only the category leaves the Mac; never the text.
            EventReporter.shared.capture(
                level: .warning,
                engine: TranscriptionModelChoice.cohereNano.engineName,
                event: "partial_transcript",
                message: "Cohere Nano stopped early and kept the text before that point",
                context: ["reason": reason.rawValue]
            )
        }
        return result.text
    }

    /// The person's one language, when every language they use (Mac
    /// languages, keyboards, saved meeting language) is the same Nano
    /// language. Read at most once a minute: it asks the keyboard list.
    func userLanguageHint() -> String? {
        let now = ProcessInfo.processInfo.systemUptime
        if let cached = cachedUserLanguageHint, now - cached.readAt < 60 { return cached.code }
        let code = CohereNanoLanguagePolicy.userLanguageHint(DictationUserLanguages.current())
        cachedUserLanguageHint = (code, now)
        return code
    }

    private func load(_ token: SupersessionEpoch.Token) async {
        await pendingUnload?.value
        guard generation.isCurrent(token), !Task.isCancelled else { return }
        modelDownloadState = engine.isDownloaded ? .loading : .downloading(progress: 0)
        let reporter = DownloadProgressReporter { [weak self] fraction in
            Task { @MainActor [weak self] in
                // `.loading` too: a file that failed its check is downloaded again.
                guard let self, self.generation.isCurrent(token) else { return }
                switch self.modelDownloadState {
                case .downloading, .loading: break
                default: return
                }
                self.modelDownloadState = fraction >= 1 ? .loading : .downloading(progress: fraction)
            }
        }
        do {
            try await engine.prepare { received, total in reporter.report(received: received, total: total) }
            guard generation.isCurrent(token), !Task.isCancelled else {
                await unloadIfAbandoned()
                return
            }
            isLoaded = true
            modelDownloadState = .ready
        } catch {
            guard generation.isCurrent(token) else {
                await unloadIfAbandoned()
                return
            }
            if Task.isCancelled || error is CancellationError {
                modelDownloadState = engine.isDownloaded ? .cached : .notLoaded
                return
            }
            modelDownloadState = .failed(Self.failureMessage(for: error))
            AppLogger.transcription.error("COHERE_NANO | model preparation failed")
        }
    }

    /// A load that finished after it was superseded must not leave the
    /// native session resident when nothing wants Nano any more.
    private func unloadIfAbandoned() async {
        guard initializationTask == nil, !isLoaded else { return }
        await engine.unload()
    }

    private static func failureMessage(for error: Error) -> String {
        switch error as? PinnedModelFailure {
        case .offline?:
            return "Cohere Nano couldn't download. Check your connection and try again."
        case .insufficientDiskSpace?:
            return "There isn't enough free disk space to download Cohere Nano."
        case .checksumMismatch?, .invalidModel?:
            return "The Cohere Nano download didn't verify. Try again."
        default:
            return "Cohere Nano couldn't load. Try again, or pick another Voice model."
        }
    }

    /// Turns byte callbacks from the download into at most ~100 updates.
    private final class DownloadProgressReporter: Sendable {
        private let lastPercent = Mutex(-1)
        private let publish: @Sendable (Double) -> Void

        init(publish: @escaping @Sendable (Double) -> Void) {
            self.publish = publish
        }

        func report(received: Int64, total: Int64) {
            guard total > 0 else { return }
            let fraction = min(1, max(0, Double(received) / Double(total)))
            let percent = Int(fraction * 100)
            let advanced = lastPercent.withLock { last in
                guard percent > last else { return false }
                last = percent
                return true
            }
            if advanced { publish(fraction) }
        }
    }
}
