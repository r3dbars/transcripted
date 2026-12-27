import AppKit
import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

/// Coordinates on-device Gemma 4 E2B smart cleanup for long or unpunctuated
/// dictations.
///
/// The helper process is never launched at app startup and never cold-loaded
/// on key-up. Recordings lasting at least `prewarmDelay` warm the helper in
/// the background while the user speaks, and key-up runs AI cleanup only when
/// the router, latency admission, and warm state all allow it. Any skip,
/// timeout, engine error, or merge-guard rejection falls back to `regexText`.
@MainActor
final class DictationSmartCleanupService {
    struct Environment {
        var isModelInstalled: @Sendable () -> Bool
        var isCleanupEnabled: @MainActor () -> Bool
        var physicalMemoryBytes: @Sendable () -> UInt64 = { ProcessInfo.processInfo.physicalMemory }
        var thermalState: @Sendable () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState }
        var isLowPowerModeEnabled: @Sendable () -> Bool = { ProcessInfo.processInfo.isLowPowerModeEnabled }

        static func live(store: PinnedModelStore = .sharedMeetingTitles) -> Environment {
            Environment(
                isModelInstalled: { store.isInstalled },
                isCleanupEnabled: { DictationCleanupPreferences.isSmartCleanupActive() }
            )
        }
    }

    struct RefineResult: Equatable, Sendable {
        enum Outcome: String, Equatable, Sendable {
            case applied
            case skippedRouter = "skipped_router"
            case skippedAdmission = "skipped_admission"
            case timedOut = "timed_out"
            case engineError = "engine_error"
            case guardRejected = "guard_rejected"
        }

        let text: String
        let usedAIOutput: Bool
        let outcome: Outcome
        let reason: String
    }

    static let shared: DictationSmartCleanupService = {
        let store = PinnedModelStore.sharedMeetingTitles
        let server = DictationSmartCleanupLlamaServer(openModel: { try store.openVerifiedModel() })
        return DictationSmartCleanupService(engine: server, environment: .live(store: store))
    }()

    /// Optional hook invoked right before the dictation helper boots so another
    /// local LLM helper (such as Meeting Titles) can yield RAM first.
    var beforeServerStart: (@MainActor () async -> Void)?

    private let engine: any DictationSmartCleanupEngine
    private let environment: Environment
    private let prewarmDelay: TimeInterval
    private let sleep: @Sendable (Duration) async throws -> Void
    private let now: @MainActor () -> TimeInterval

    private var activeRefinements = 0
    var isRefining: Bool { activeRefinements > 0 }
    private(set) var isRecording = false
    var isServerWarm: Bool { engine.isWarm }

    private var estimator = DictationSmartCleanupTimingEstimator()
    private var prewarmTask: Task<Void, Never>?
    private var prewarmTimerPending = false
    private var prewarmGeneration: UInt64 = 0
    private var activeWarmTask: Task<Bool, Never>?
    private var activeWarmGeneration: UInt64 = 0
    private var stopEpoch: UInt64 = 0
    private var idleTTLTask: Task<Void, Never>?
    private var idleTTLGeneration: UInt64 = 0
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var stopTriggerObservers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    private var launched = false

    init(
        engine: any DictationSmartCleanupEngine,
        environment: Environment = .live(),
        prewarmDelay: TimeInterval = DictationSmartCleanupAdmission.prewarmDelaySeconds,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.engine = engine
        self.environment = environment
        self.prewarmDelay = prewarmDelay
        self.sleep = sleep
        self.now = now
    }

    // MARK: - Lifecycle

    /// Reaps any orphaned helper left by a previous crash and listens for
    /// memory pressure; never launches `llama-server` eagerly at startup.
    func launch() {
        guard !launched else { return }
        launched = true
        let engine = self.engine
        Task.detached(priority: .utility) { await engine.reapOrphaned() }

        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                await self?.stopForMemoryPressure()
            }
        }
        source.resume()
        memoryPressureSource = source
        observeStopTriggers()
    }

    /// Every user gets memory-pressure events, but few have a helper running.
    /// With nothing warm, warming or about to warm, this returns before the
    /// log line: its redaction runs on the main thread, and a Mac short on
    /// memory is where that shows up as a hang.
    static var benchKeepsOldHandler = false
    static var benchHandlerDone: ((Double) -> Void)?

    func stopForMemoryPressure() async {
        let benchBegin = DispatchTime.now().uptimeNanoseconds
        defer { Self.benchHandlerDone?(Double(DispatchTime.now().uptimeNanoseconds - benchBegin) / 1_000_000) }
        guard Self.benchKeepsOldHandler || engine.isWarm || activeWarmTask != nil || prewarmTimerPending else { return }
        logDiagnostic(
            level: "info",
            message: "Smart dictation cleanup stopping on memory pressure",
            metadata: ["outcome": "memory_pressure_stop"]
        )
        await stop()
    }

    /// Lets go of a warm helper (about 3 GB) as soon as nothing can use it:
    /// when the Mac goes to sleep, or when Smart Cleanup is turned off. The
    /// next long take warms it again while the user speaks, the same as after
    /// the idle timeout, so nothing the user sees changes. A take being
    /// recorded or refined is never interrupted (`stopIfIdle`).
    private func observeStopTriggers() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let sleepToken = workspaceCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stopIfWarmAndIdle(outcome: "system_sleep_stop")
            }
        }
        // Every write to the app's standard defaults lands here, so the check
        // is two bool reads and only a warm helper with cleanup off goes
        // further. Other suites never hold the Smart Cleanup setting.
        let defaultsToken = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.environment.isCleanupEnabled() else { return }
                self.stopIfWarmAndIdle(outcome: "cleanup_disabled_stop")
            }
        }
        stopTriggerObservers = [
            (workspaceCenter, sleepToken),
            (NotificationCenter.default, defaultsToken),
        ]
    }

    private func stopIfWarmAndIdle(outcome: String) {
        guard engine.isWarm || activeWarmTask != nil, !isRefining, !isRecording else { return }
        logDiagnostic(
            level: "info",
            message: "Smart dictation cleanup stopping while idle",
            metadata: ["outcome": outcome]
        )
        Task { @MainActor [weak self] in
            await self?.stopIfIdle()
        }
    }

    /// Schedules delayed pre-warm for a recording. Short takes (< `prewarmDelay`)
    /// cancel the timer in `noteRecordingEnded()` and never wake `llama-server`.
    func noteRecordingStarted(customDictionaryTerms: [String]) {
        isRecording = true
        cancelIdleTTLTimer()
        cancelPrewarmTimer()
        let generation = prewarmGeneration
        let delay = prewarmDelay
        let terms = customDictionaryTerms
        prewarmTimerPending = true

        prewarmTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.prewarmGeneration == generation {
                    self.prewarmTimerPending = false
                    self.prewarmTask = nil
                }
                if self.engine.isWarm, !self.isRecording, !self.isRefining, self.idleTTLTask == nil {
                    self.armIdleTTLTimer()
                }
            }
            if delay > 0 {
                do { try await self.sleep(.seconds(delay)) } catch { return }
            }
            guard !Task.isCancelled, self.prewarmGeneration == generation, self.isRecording else { return }
            self.prewarmTimerPending = false

            let snapshot = self.makeSnapshot(cleanupEnabled: self.environment.isCleanupEnabled())
            guard DictationSmartCleanupAdmission.canPrewarm(snapshot: snapshot) == nil else { return }

            let warmed = await self.ensureServerWarm()
            guard warmed, !Task.isCancelled, self.prewarmGeneration == generation else { return }
            if let body = await Self.encodePrewarmBody(customDictionaryTerms: terms) {
                guard !Task.isCancelled, self.prewarmGeneration == generation else { return }
                await self.engine.prewarm(body: body)
            }
            guard !Task.isCancelled, self.prewarmGeneration == generation else { return }
            if self.engine.isWarm, !self.isRefining, !self.isRecording {
                self.armIdleTTLTimer()
            }
        }
    }

    /// Marks recording inactive and cancels a pending pre-warm timer if it has
    /// not fired yet.
    func noteRecordingEnded() {
        isRecording = false
        if prewarmTimerPending {
            cancelPrewarmTimer()
        }
        if engine.isWarm, !isRefining { armIdleTTLTimer() }
    }

    /// Refines regex-cleaned dictation text with the warm local model when
    /// routed and admitted. Never cold-loads on key-up and always falls back
    /// cleanly to `regexText`.
    func refineIfNeeded(
        regexText: String,
        protectedTerms: Set<String> = [],
        cleanupEnabled: Bool = true
    ) async -> RefineResult {
        let startedAt = now()
        guard cleanupEnabled, !regexText.isEmpty else {
            return RefineResult(
                text: regexText,
                usedAIOutput: false,
                outcome: .skippedAdmission,
                reason: cleanupEnabled ? "empty_input" : "cleanup_disabled"
            )
        }

        let route = DictationSmartCleanupRouter.decide(for: regexText)
        guard route.shouldUseAI else {
            return fallback(
                regexText,
                outcome: .skippedRouter,
                reason: route.reason.rawValue,
                wordCount: route.wordCount,
                message: "Smart dictation cleanup skipped by router"
            )
        }

        // Short-circuit before checking `store.isInstalled` so a cold server
        // never performs synchronous `lstat()` on `@MainActor`.
        guard engine.isWarm else {
            return fallback(
                regexText,
                outcome: .skippedAdmission,
                reason: DictationSmartCleanupAdmission.SkipReason.serverNotWarm.rawValue,
                wordCount: route.wordCount,
                message: "Smart dictation cleanup skipped by admission"
            )
        }

        let admission = DictationSmartCleanupAdmission.evaluate(
            wordCount: route.wordCount,
            snapshot: makeSnapshot(cleanupEnabled: cleanupEnabled),
            estimator: estimator
        )
        guard admission.admitted else {
            let reason = admission.skipReason?.rawValue ?? DictationSmartCleanupAdmission.SkipReason.serverNotWarm.rawValue
            return fallback(
                regexText,
                outcome: .skippedAdmission,
                reason: reason,
                wordCount: route.wordCount,
                estimatedMs: admission.estimatedMs,
                message: "Smart dictation cleanup skipped by admission"
            )
        }

        cancelIdleTTLTimer()
        activeRefinements += 1
        defer {
            activeRefinements = max(0, activeRefinements - 1)
            if engine.isWarm, !isRecording, !isRefining { armIdleTTLTimer() }
        }

        guard let body = await Self.encodeCompletionBody(
            for: regexText,
            wordCount: route.wordCount,
            customDictionaryTerms: protectedTerms.sorted()
        ) else {
            return fallback(regexText, outcome: .engineError, reason: "prompt_encode_failed", wordCount: route.wordCount)
        }

        let completion: DictationSmartCleanupCompletion
        do {
            completion = try await Self.completeWithTimeout(
                engine: engine,
                body: body,
                timeoutSeconds: admission.hardTimeoutSeconds,
                sleep: sleep
            )
        } catch let error as DictationSmartCleanupServerError where error == .timedOut {
            return fallback(
                regexText,
                outcome: .timedOut,
                reason: "hard_timeout",
                wordCount: route.wordCount,
                estimatedMs: admission.estimatedMs,
                elapsedMs: elapsedMilliseconds(since: startedAt),
                level: "warning",
                message: "Smart dictation cleanup timed out"
            )
        } catch {
            return fallback(
                regexText,
                outcome: .engineError,
                reason: error is CancellationError ? "cancelled" : "request_failed",
                wordCount: route.wordCount,
                estimatedMs: admission.estimatedMs,
                elapsedMs: elapsedMilliseconds(since: startedAt),
                level: "warning",
                message: "Smart dictation cleanup failed"
            )
        }

        estimator.record(
            predictedTokensPerSecond: completion.predictedTokensPerSecond,
            promptMs: completion.promptMs
        )
        let guarded = await Self.applyMergeGuard(
            input: regexText,
            candidate: completion.content,
            customDictionaryTerms: protectedTerms
        )
        let elapsedMs = elapsedMilliseconds(since: startedAt)
        guard guarded.usedAIOutput else {
            return fallback(
                regexText,
                outcome: .guardRejected,
                reason: guarded.fallbackReason?.rawValue ?? "guardRejected",
                wordCount: route.wordCount,
                estimatedMs: admission.estimatedMs,
                elapsedMs: elapsedMs,
                message: "Smart dictation cleanup rejected by merge guard"
            )
        }
        logDiagnostic(
            level: "info",
            message: "Smart dictation cleanup applied",
            metadata: [
                "outcome": RefineResult.Outcome.applied.rawValue,
                "reason": "ok",
                "word_count": "\(route.wordCount)",
                "est_ms": "\(admission.estimatedMs)",
                "elapsed_ms": "\(elapsedMs)",
            ]
        )
        return RefineResult(text: guarded.text, usedAIOutput: true, outcome: .applied, reason: "ok")
    }

    /// Stops the helper only when neither refining nor actively recording.
    /// Returns `true` only when idle and confirmed stopped (`!engine.isWarm`).
    @discardableResult
    func stopIfIdle() async -> Bool {
        guard !isRefining, !isRecording else { return false }
        await stop()
        return !isRefining && !isRecording && !engine.isWarm
    }

    func stop() async {
        stopEpoch &+= 1
        cancelTimers(includeActiveWarm: true)
        await engine.stop()
    }

    func stopNow() {
        stopEpoch &+= 1
        cancelTimers(includeActiveWarm: true)
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        for observer in stopTriggerObservers {
            observer.center.removeObserver(observer.token)
        }
        stopTriggerObservers = []
        engine.stopNow()
    }

    // MARK: - Helpers

    private func ensureServerWarm() async -> Bool {
        if engine.isWarm { return true }
        if let existing = activeWarmTask {
            return await existing.value
        }
        let warmEpoch = stopEpoch
        activeWarmGeneration &+= 1
        let warmGeneration = activeWarmGeneration
        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return false }
            defer {
                if self.activeWarmGeneration == warmGeneration {
                    self.activeWarmTask = nil
                }
                if self.engine.isWarm, !self.isRecording, !self.isRefining, self.idleTTLTask == nil {
                    self.armIdleTTLTimer()
                }
            }
            if let beforeServerStart = self.beforeServerStart {
                await beforeServerStart()
            }
            guard !Task.isCancelled, self.stopEpoch == warmEpoch else { return false }
            do {
                try await self.engine.ensureWarm()
            } catch {
                self.logDiagnostic(
                    level: "warning",
                    message: "Smart dictation cleanup prewarm failed",
                    metadata: ["outcome": "prewarm_failed"]
                )
                return false
            }
            if Task.isCancelled || self.stopEpoch != warmEpoch {
                if self.stopEpoch != warmEpoch {
                    await self.engine.stop()
                }
                return false
            }
            return self.engine.isWarm
        }
        activeWarmTask = task
        return await task.value
    }

    private func cancelPrewarmTimer() {
        prewarmGeneration &+= 1
        prewarmTimerPending = false
        prewarmTask?.cancel()
        prewarmTask = nil
    }

    private func cancelTimers(includeActiveWarm: Bool = false) {
        cancelPrewarmTimer()
        if includeActiveWarm {
            activeWarmGeneration &+= 1
            activeWarmTask?.cancel()
            activeWarmTask = nil
        }
        cancelIdleTTLTimer()
    }

    private func makeSnapshot(cleanupEnabled: Bool) -> DictationSmartCleanupAdmission.EnvironmentSnapshot {
        DictationSmartCleanupAdmission.EnvironmentSnapshot(
            cleanupEnabled: cleanupEnabled,
            modelInstalled: environment.isModelInstalled(),
            physicalMemoryBytes: environment.physicalMemoryBytes(),
            thermalState: environment.thermalState(),
            isLowPowerModeEnabled: environment.isLowPowerModeEnabled(),
            isServerWarm: engine.isWarm
        )
    }

    private func armIdleTTLTimer() {
        cancelIdleTTLTimer()
        idleTTLGeneration &+= 1
        let generation = idleTTLGeneration
        // Smart Cleanup turned off while a take was recording or refining
        // (the defaults trigger skips busy helpers): nothing will use the
        // helper again, so let go of it now instead of after the idle wait.
        let ttl: TimeInterval = environment.isCleanupEnabled()
            ? DictationSmartCleanupAdmission.idleTTLSeconds(physicalMemoryBytes: environment.physicalMemoryBytes())
            : 0
        idleTTLTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.idleTTLGeneration == generation { self.idleTTLTask = nil } }
            if ttl > 0 {
                do { try await self.sleep(.seconds(ttl)) } catch { return }
            }
            guard !Task.isCancelled, self.idleTTLGeneration == generation else { return }
            guard !self.isRefining, !self.isRecording else { return }
            self.stopEpoch &+= 1
            self.cancelPrewarmTimer()
            self.activeWarmGeneration &+= 1
            self.activeWarmTask?.cancel()
            self.activeWarmTask = nil
            await self.engine.stop()
        }
    }

    private func cancelIdleTTLTimer() {
        idleTTLGeneration &+= 1
        idleTTLTask?.cancel()
        idleTTLTask = nil
    }

    private func elapsedMilliseconds(since startedAt: TimeInterval) -> Int {
        max(0, Int(((now() - startedAt) * 1_000).rounded()))
    }

    private func fallback(
        _ regexText: String,
        outcome: RefineResult.Outcome,
        reason: String,
        wordCount: Int,
        estimatedMs: Int? = nil,
        elapsedMs: Int? = nil,
        level: String = "info",
        message: String? = nil
    ) -> RefineResult {
        if let message {
            var metadata = [
                "outcome": outcome.rawValue,
                "reason": reason,
                "word_count": "\(wordCount)",
            ]
            if let estimatedMs { metadata["est_ms"] = "\(estimatedMs)" }
            if let elapsedMs { metadata["elapsed_ms"] = "\(elapsedMs)" }
            logDiagnostic(level: level, message: message, metadata: metadata)
        }
        return RefineResult(text: regexText, usedAIOutput: false, outcome: outcome, reason: reason)
    }

    private nonisolated static func encodeCompletionBody(
        for text: String,
        wordCount: Int,
        customDictionaryTerms: [String]
    ) async -> Data? {
        await Task.detached(priority: .userInitiated) {
            try? DictationSmartCleanupPrompt.completionRequestBody(
                for: text,
                wordCount: wordCount,
                customDictionaryTerms: customDictionaryTerms
            )
        }.value
    }

    private nonisolated static func encodePrewarmBody(
        customDictionaryTerms: [String]
    ) async -> Data? {
        await Task.detached(priority: .utility) {
            try? DictationSmartCleanupPrompt.prewarmRequestBody(customDictionaryTerms: customDictionaryTerms)
        }.value
    }

    private nonisolated static func applyMergeGuard(
        input: String,
        candidate: String,
        customDictionaryTerms: Set<String>
    ) async -> DictationSmartCleanupMergeGuard.Output {
        await Task.detached(priority: .userInitiated) {
            DictationSmartCleanupMergeGuard.apply(
                input: input,
                candidate: candidate,
                customDictionaryTerms: customDictionaryTerms
            )
        }.value
    }

    private nonisolated static func completeWithTimeout(
        engine: any DictationSmartCleanupEngine,
        body: Data,
        timeoutSeconds: TimeInterval,
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) async throws -> DictationSmartCleanupCompletion {
        try await withThrowingTaskGroup(of: DictationSmartCleanupCompletion.self) { group in
            group.addTask(priority: .userInitiated) {
                try await engine.complete(body: body, timeout: timeoutSeconds)
            }
            group.addTask(priority: .userInitiated) {
                try await sleep(.seconds(max(0.001, timeoutSeconds)))
                throw DictationSmartCleanupServerError.timedOut
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw DictationSmartCleanupServerError.requestFailed
            }
            return first
        }
    }

    private func logDiagnostic(level: String, message: String, metadata: [String: String]) {
        #if canImport(TranscriptedCore)
        if level == "warning" {
            AppLogger.pipeline.warning(message, metadata)
        } else {
            AppLogger.pipeline.info(message, metadata)
        }
        #else
        _ = (level, message, metadata)
        #endif
    }
}
