import Foundation
import Synchronization
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

/// Main-actor state for Cohere Transcribe 2 models (Nano and 2B), shaped like
/// `WhisperEngine`'s: one deduplicated load at a time (download first when
/// needed) with published progress scoped to `stateOwner`, cancellation and
/// unloading. `STTRouter` owns the foreground and background-warmup leases;
/// this only does what it's told.
@MainActor
final class CohereNanoModel: ObservableObject {
    @Published private(set) var modelDownloadState: ParakeetModelState = .notLoaded
    private(set) var stateOwner: CohereModelVariant?
    private(set) var loadedVariant: CohereModelVariant?

    private let engine: CohereNanoEngine
    private var initializationTask: Task<Void, Never>?
    /// Active or unwinding load tasks per variant. Retained until each task
    /// finishes so `removeDownload(variant:)` can await a cancelled download
    /// even after `release(variant:)` cleared `initializationTask`.
    private var inFlightLoads: [CohereModelVariant: [UUID: Task<Void, Never>]] = [:]
    /// The last release's unload. A new load waits for it, so it can't free
    /// the session that load just opened or collide on bridge.c's single
    /// active_engine slot.
    private var pendingUnload: Task<Void, Never>?
    private var cachedUserLanguageHint: (code: String?, readAt: TimeInterval)?
    private var generation = SupersessionEpoch()
    private let physicalMemoryBytes: UInt64

    init(
        engine: CohereNanoEngine = .shared,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) {
        self.engine = engine
        self.physicalMemoryBytes = physicalMemoryBytes
    }

    func isDownloaded(for variant: CohereModelVariant) -> Bool {
        engine.isDownloaded(variant)
    }

    func bytesOnDisk(for variant: CohereModelVariant) -> Int64 {
        engine.bytesOnDisk(variant)
    }

    func isReady(for variant: CohereModelVariant) -> Bool {
        loadedVariant == variant && stateOwner == variant && modelDownloadState.isReady
    }

    func modelDownloadState(
        for variant: CohereModelVariant,
        emittedState: ParakeetModelState? = nil
    ) -> ParakeetModelState {
        // A shared Cohere engine's publication belongs to one concrete variant.
        // Non-owner variants report `.cached` or `.notLoaded` from disk so
        // switching between Cohere Nano and Cohere Transcribe 2B never flashes
        // the other's `.ready` or `.downloading` state.
        let isDownloaded = engine.isDownloaded(variant)
        guard variant == stateOwner else { return isDownloaded ? .cached : .notLoaded }
        return emittedState ?? modelDownloadState
    }

    /// Marks `variant` wanted the moment it's picked or claimed, before any
    /// warmup hop or a lease that defers its load, so a removal already
    /// queued on the engine leaves its files alone.
    /// No-op for a non-Cohere model.
    func noteSelection(of model: TranscriptionModelChoice) {
        guard let variant = model.cohereVariant else { return }
        engine.noteUse(of: variant)
    }

    /// A cancelled caller stops waiting at once (so the router's lease for
    /// it ends) while the shared load carries on; cancel the load itself
    /// with `cancel()` or `release(variant:)`.
    func initialize(variant: CohereModelVariant) async {
        if isReady(for: variant) { return }
        engine.noteUse(of: variant)
        if let initializationTask, stateOwner == variant {
            await SharedLoadWaiter.wait(for: initializationTask)
            return
        }
        guard !Task.isCancelled else { return }
        // Install the replacement task synchronously before suspending so a
        // rapid third caller always chains behind it rather than racing two
        // uncancelled prepares across actor re-entrancy.
        let previousTask = initializationTask
        if previousTask != nil {
            cancel()
        }
        if let loadedVariant, loadedVariant != variant {
            release(variant: loadedVariant)
        }
        let token = generation.begin()
        let loadID = UUID()
        // Owner and state change together, so nobody reads the previous
        // variant's failure or `.cached` under this variant's name.
        stateOwner = variant
        if let refusal = TranscriptionModelVisibilityPolicy.cohereLoadRefusal(
            for: variant, physicalMemoryBytes: physicalMemoryBytes
        ) {
            modelDownloadState = .failed(refusal)
            AppLogger.transcription.error("COHERE | \(variant.rawValue) needs more memory than this Mac has")
            return
        }
        modelDownloadState = engine.isDownloaded(variant) ? .loading : .downloading(progress: 0)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.inFlightLoads[variant]?.removeValue(forKey: loadID)
                // Cleared here, not by the caller: a cancelled caller stops
                // waiting before the load ends.
                if self.generation.finishIfCurrent(token) {
                    self.initializationTask = nil
                }
            }
            await self.load(token, variant: variant, awaiting: previousTask)
        }
        initializationTask = task
        inFlightLoads[variant, default: [:]][loadID] = task
        await SharedLoadWaiter.wait(for: task)
    }

    /// Stops a download or load in progress. A partial download stays for
    /// next time.
    func cancel() {
        generation.invalidate()
        initializationTask?.cancel()
        initializationTask = nil
        if let owner = stateOwner, loadedVariant != owner {
            modelDownloadState = engine.isDownloaded(owner) ? .cached : .notLoaded
        }
    }

    /// Frees the native session for `variant` (or whichever variant is loaded
    /// when `variant` is nil).
    func release(variant: CohereModelVariant? = nil) {
        if let variant, stateOwner != variant, loadedVariant != variant { return }
        cancel()
        if variant == nil || loadedVariant == variant {
            loadedVariant = nil
        }
        if let owner = stateOwner, variant == nil || owner == variant {
            modelDownloadState = engine.isDownloaded(owner) ? .cached : .notLoaded
            stateOwner = nil
        }
        let engine = engine
        let previous = pendingUnload
        pendingUnload = Task {
            await previous?.value
            await engine.unload(variant: variant)
        }
    }

    /// Deletes the downloaded weights for `variant`. Only offered while
    /// `variant` isn't the selected Voice model; leaves any other loaded
    /// Cohere variant untouched.
    @discardableResult
    func removeDownload(
        variant: CohereModelVariant,
        isStillUnused: () -> Bool = { true }
    ) async throws -> Int64 {
        if stateOwner == variant || loadedVariant == variant {
            release(variant: variant)
        }
        // Snapshot only the cancelling tasks already in flight so a newly
        // started download after re-selecting this variant isn't awaited and
        // then deleted out from under the user.
        let unwinding = Array((inFlightLoads[variant] ?? [:]).values)
        for task in unwinding {
            await task.value
        }
        guard isStillUnused(),
              stateOwner != variant,
              loadedVariant != variant,
              (inFlightLoads[variant]?.isEmpty ?? true)
        else {
            throw CohereNanoEngine.Failure.inUse(variant)
        }
        // The engine may be busy with the other variant. If this one is
        // picked again before the removal gets its turn, the files stay.
        return try await engine.removeDownload(variant: variant, expectedUseEpoch: engine.useEpoch(of: variant))
    }

    func transcribe(
        _ samples: [Float],
        variant: CohereModelVariant,
        style: CohereNanoEngine.TranscriptStyle,
        languageCode: String?
    ) async throws -> String {
        let result = try await engine.transcribe(samples, variant: variant, style: style, languageCode: languageCode)
        if let reason = result.partialReason {
            // Only the category leaves the Mac; never the text.
            EventReporter.shared.capture(
                level: .warning,
                engine: variant.modelChoice.engineName,
                event: "partial_transcript",
                message: "\(variant.modelChoice.title) stopped early and kept the text before that point",
                context: ["reason": reason.rawValue]
            )
        }
        return result.text
    }

    /// The person's one language, when every language they use (Mac
    /// languages, keyboards, saved meeting language) is the same Cohere
    /// language. Read at most once a minute: it asks the keyboard list.
    func userLanguageHint() -> String? {
        let now = ProcessInfo.processInfo.systemUptime
        if let cached = cachedUserLanguageHint, now - cached.readAt < 60 { return cached.code }
        let code = CohereNanoLanguagePolicy.userLanguageHint(DictationUserLanguages.current())
        cachedUserLanguageHint = (code, now)
        return code
    }

    private func load(
        _ token: SupersessionEpoch.Token,
        variant: CohereModelVariant,
        awaiting previousTask: Task<Void, Never>?
    ) async {
        await previousTask?.value
        await pendingUnload?.value
        guard generation.isCurrent(token), !Task.isCancelled else { return }
        stateOwner = variant
        modelDownloadState = engine.isDownloaded(variant) ? .loading : .downloading(progress: 0)
        let reporter = DownloadProgressReporter { [weak self] fraction in
            Task { @MainActor [weak self] in
                // `.loading` too: a file that failed its check is downloaded again.
                guard let self, self.generation.isCurrent(token), self.stateOwner == variant else { return }
                switch self.modelDownloadState {
                case .downloading, .loading: break
                default: return
                }
                self.modelDownloadState = fraction >= 1 ? .loading : .downloading(progress: fraction)
            }
        }
        do {
            try await engine.prepare(variant: variant) { received, total in
                reporter.report(received: received, total: total)
            }
            guard generation.isCurrent(token), !Task.isCancelled else {
                await unloadIfAbandoned(variant: variant)
                return
            }
            loadedVariant = variant
            stateOwner = variant
            modelDownloadState = .ready
        } catch {
            guard generation.isCurrent(token) else {
                await unloadIfAbandoned(variant: variant)
                return
            }
            if Task.isCancelled || error is CancellationError {
                modelDownloadState = engine.isDownloaded(variant) ? .cached : .notLoaded
                return
            }
            modelDownloadState = .failed(Self.failureMessage(for: error, variant: variant))
            AppLogger.transcription.error("COHERE | \(variant.rawValue) model preparation failed")
            // Only a fixed category leaves the Mac; never the raw error.
            EventReporter.shared.capture(
                level: .error,
                engine: variant.modelChoice.engineName,
                event: "model_init_failed",
                message: "\(variant.modelChoice.title) model preparation failed",
                context: [
                    "model": variant.modelChoice.rawValue,
                    "failure_kind": Self.failureKind(for: error),
                ]
            )
        }
    }

    /// A load that finished after it was superseded must not leave that
    /// variant's native session resident when nothing wants it any more.
    private func unloadIfAbandoned(variant: CohereModelVariant) async {
        guard loadedVariant != variant, !(initializationTask != nil && stateOwner == variant) else { return }
        await engine.unload(variant: variant)
    }

    private static func failureKind(for error: Error) -> String {
        switch error as? PinnedModelFailure {
        case .offline?: return "offline"
        case .insufficientDiskSpace?: return "insufficient_disk_space"
        case .checksumMismatch?, .invalidModel?: return "verification_failed"
        default: return "load_failed"
        }
    }

    private static func failureMessage(for error: Error, variant: CohereModelVariant) -> String {
        let title = variant.modelChoice.title
        switch error as? PinnedModelFailure {
        case .offline?:
            return "\(title) couldn't download. Check your connection and try again."
        case .insufficientDiskSpace?:
            return "There isn't enough free disk space to download \(title)."
        case .checksumMismatch?, .invalidModel?:
            return "The \(title) download didn't verify. Try again."
        default:
            return "\(title) couldn't load. Try again, or pick another Voice model."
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
