// DictationSession.swift
// Engine-facing dictation orchestration: the recovery wait loop and the other
// STTRouter decisions. DictationSessionController turns the results into UI.

import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

/// Live dependencies supplied by the composition root. Meeting state stays
/// behind booleans/actions so Speech never names the app or meeting controller.
@MainActor
protocol DictationSessionHost: AnyObject {
    var sttRouter: STTRouter { get }
    var logger: AppLogSink { get }
    var canShareMeetingMicWithDictation: Bool { get }
    var shouldBlockDictationForActiveMeetingCapture: Bool { get }
    func startDictationFromActiveMeetingMic() -> Bool
    func recordDictationStartedAfterWait()
}

extension DictationSession {
    // MARK: - Meeting-mic sharing / availability

    func dictationStartUnavailableReason(appState: DictationSessionHost) -> String? {
        return DictationStartAvailabilityPolicy.unavailableReason(
            hasActiveMeetingCapture: appState.shouldBlockDictationForActiveMeetingCapture,
            canShareMeetingMic: appState.canShareMeetingMicWithDictation
        )
    }

    // MARK: - Recording start

    func startPathDecision(appState: DictationSessionHost) -> StartPathDecision {
        let recordingModelLoadFailed: Bool
        if case .failed = appState.sttRouter.recordingModelDownloadState {
            recordingModelLoadFailed = true
        } else {
            recordingModelLoadFailed = false
        }
        return .decide(
            isRecordingModelLoaded: appState.sttRouter.isRecordingModelLoaded,
            recordingModelLoadFailed: recordingModelLoadFailed
        )
    }

    func startDictationAudioRecording(
        appState: DictationSessionHost,
        isRecoveryAttempt: Bool = false,
        // No defaults: every native start says which session its stage
        // reports belong to and what happens after a failed open, so the
        // recovery loop can't silently drop either one. `onStartFailed` is
        // non-optional on purpose: passing nil here would silently drop the
        // background-hotkey focus recovery, so the compiler refuses it.
        isCurrentSession: () -> Bool,
        onStartStageChanged: ((DictationMicrophoneStartStage) -> Void)?,
        onStartFailed: @escaping () async -> Void
    ) async -> Bool {
        if appState.canShareMeetingMicWithDictation {
            if appState.startDictationFromActiveMeetingMic() {
                return true
            }
            // The meeting may have entered stop between the caller's first
            // observation and the atomic handoff. Only fall back to the
            // normal mic once capture no longer owns the route.
            if appState.canShareMeetingMicWithDictation {
                return false
            }
        }
        return await DictationNativeMicrophoneStart.run(
            isRecoveryAttempt: isRecoveryAttempt,
            isCurrentSession: isCurrentSession,
            onStartStageChanged: onStartStageChanged,
            onStartFailed: onStartFailed,
            startRecording: { await appState.sttRouter.startRecording() },
            startRecordingRecoveryAttempt: { await appState.sttRouter.startRecordingRecoveryAttempt() }
        )
    }

    /// Reads the current fast-path plan (skip loading vs. wait) from the live
    /// STTRouter recovery flags, mirroring the read `beginDictationRecording`
    /// used to make before it decides whether to show loading UI.
    func recordingStartPlan(
        appState: DictationSessionHost,
        canUseMeetingMic: Bool
    ) -> DictationRecordingStartOverlayPolicy.Plan {
        DictationRecordingStartOverlayPolicy.plan(
            isRecovering: canUseMeetingMic ? false : appState.sttRouter.isRecovering,
            inputFormatReady: canUseMeetingMic ? true : appState.sttRouter.inputFormatReady
        )
    }

    // MARK: - Engine reset / cancel

    /// The STTRouter-touching half of the controller's failed-start cleanup.
    /// The controller still owns clearing its own task handles and
    /// `isDictating` — this only performs the engine-facing reset, in the
    /// same order the inline version did.
    func resetEngineAfterFailedStart(
        appState: DictationSessionHost,
        hardReset: Bool,
        reason: String
    ) async {
        if hardReset {
            appState.sttRouter.abandonBlockedRecordingStart(reason: reason)
        } else {
            await appState.sttRouter.resetAfterFailedRecordingStart()
        }
    }

    // MARK: - Model warmup wait loop

    /// Waits for the recording model: retries a failed load, joins one in flight, or starts one.
    func waitForModelAndStart(
        appState: DictationSessionHost,
        isDictating: @escaping () -> Bool,
        onModelStateUpdate: @escaping (ParakeetModelState) -> Void
    ) async -> ModelWarmupOutcome {
        let deadline = ProcessInfo.processInfo.systemUptime
            + TranscriptedConstants.modelLoadWaitBudget
        if case .failed = appState.sttRouter.recordingModelDownloadState {
            // Retry once, observing the new attempt without awaiting native load.
            appState.sttRouter.requestRecordingModelInitialization()
            await appState.sttRouter.waitForRecordingModelLoadProgress(until: deadline)
        }

        while ProcessInfo.processInfo.systemUptime < deadline {
            guard !Task.isCancelled, isDictating() else { return .aborted }

            let modelState = appState.sttRouter.recordingModelDownloadState
            onModelStateUpdate(modelState)

            switch modelState {
            case .ready:
                return .ready
            case .failed(let message):
                return .failed(message)
            case .notLoaded, .cached:
                appState.sttRouter.requestRecordingModelInitialization()
                await appState.sttRouter.waitForRecordingModelLoadProgress(until: deadline)
            case .downloading, .loading:
                // Observe progress without letting a shared native load outlive
                // this caller's deadline or cancellation.
                await appState.sttRouter.waitForRecordingModelLoadProgress(until: deadline)
            }
        }

        guard !Task.isCancelled else { return .aborted }
        return .timedOut
    }

    // MARK: - Recovery wait loop

    /// The recovery wait loop. The caller owns the mic-permission gate.
    /// `onRecordingStarted` runs before the started-after-wait telemetry, so
    /// the overlay shows listening first; sound and timeout follow `.started`.
    func waitForEngineAndStart(
        appState: DictationSessionHost,
        sessionStartTime: CFAbsoluteTime,
        isDictating: @escaping () -> Bool,
        onStartFailed: @escaping () async -> Void,
        onStartStageChanged: ((DictationMicrophoneStartStage) -> Void)?,
        onWaitUpdate: @escaping (WaitStatus) -> Void,
        onRecordingStarted: @escaping () -> Void
    ) async -> StartOutcome {
        let startedAt = ProcessInfo.processInfo.systemUptime
        let deadline = startedAt + TranscriptedConstants.dictationRecoveryBudget
        var startAttempts = 0
        var bluetoothFailures = DictationBluetoothStartFailures()
        var readyStartFailures = 0
        var recoveryStartAttempts = 0
        var readinessRefreshes = 0
        var forcedReadinessRecoveries = 0
        var readinessRefreshTimedOut = false
        var nextReadinessRefreshAt = startedAt
        let readinessRefresher = DictationReadinessRefreshRunner()
        defer {
            readinessRefresher.cancel()
        }

        if !appState.sttRouter.isRecovering, !appState.sttRouter.inputFormatReady {
            if readinessRefresher.start(appState: appState) {
                readinessRefreshes += 1
            }
            nextReadinessRefreshAt = ProcessInfo.processInfo.systemUptime + TranscriptedConstants.dictationReadinessRefreshInterval
        }

        recoveryLoop: while ProcessInfo.processInfo.systemUptime < deadline {
            guard isDictating(), !Task.isCancelled else { return .aborted }

            let now = ProcessInfo.processInfo.systemUptime
            if let staleRefresh = readinessRefresher.cancelIfTimedOut(now: now) {
                readinessRefreshTimedOut = true
                DiagnosticsTrail.record(
                    logger: appState.logger,
                    level: .warning,
                    engine: "dictation",
                    event: "dictation_readiness_refresh_timeout",
                    message: "Dictation input-readiness refresh timed out while waiting to start",
                    context: dictationContext(
                        appState: appState,
                        extra: [
                            "operation": staleRefresh.operation,
                            "elapsed_ms": "\(Int(staleRefresh.elapsed * 1000))",
                            "readiness_refreshes": "\(readinessRefreshes)",
                            "is_recovering": "\(appState.sttRouter.isRecovering)",
                            "format_ready": "\(appState.sttRouter.inputFormatReady)"
                        ]
                    )
                )
            }

            let elapsed = now - startedAt
            let isRecovering = appState.sttRouter.isRecovering
            let inputFormatReady = appState.sttRouter.inputFormatReady
            onWaitUpdate(
                WaitStatus(
                    elapsed: elapsed,
                    deviceName: appState.sttRouter.inputDeviceName,
                    isRecovering: isRecovering,
                    inputFormatReady: inputFormatReady,
                    startAttempts: startAttempts
                )
            )

            let action = DictationReadinessWaitPolicy.action(
                isRecovering: isRecovering,
                inputFormatReady: inputFormatReady,
                readyStartFailures: readyStartFailures,
                readinessRefreshes: readinessRefreshes,
                forcedRecoveryAttempts: forcedReadinessRecoveries,
                recoveryStartAttempts: recoveryStartAttempts,
                readinessRefreshTimedOut: readinessRefreshTimedOut
            )
            switch action {
            case .waitForRecovery:
                break

            case .refreshInputReadiness:
                if now >= nextReadinessRefreshAt {
                    if readinessRefresher.start(appState: appState) {
                        readinessRefreshes += 1
                    }
                    nextReadinessRefreshAt = ProcessInfo.processInfo.systemUptime + TranscriptedConstants.dictationReadinessRefreshInterval
                }

            case .forceInputRecovery:
                if readinessRefresher.startForcedRecovery(
                    appState: appState,
                    reason: "dictation_readiness_wait_stalled"
                ) {
                    forcedReadinessRecoveries += 1
                    readinessRefreshes = 0
                    nextReadinessRefreshAt = ProcessInfo.processInfo.systemUptime + TranscriptedConstants.dictationReadinessRefreshInterval
                }

            case .startRecoveryRecording, .startRecording:
                let isRecoveryAttempt = (action == .startRecoveryRecording)
                let outcome = await performStartAttempt(
                    appState: appState,
                    isRecoveryAttempt: isRecoveryAttempt,
                    startedAt: startedAt,
                    sessionStartTime: sessionStartTime,
                    isDictating: isDictating,
                    onStartFailed: onStartFailed,
                    onStartStageChanged: onStartStageChanged,
                    onRecordingStarted: onRecordingStarted,
                    bluetoothFailures: &bluetoothFailures,
                    startAttempts: &startAttempts,
                    recoveryStartAttempts: &recoveryStartAttempts,
                    readyStartFailures: &readyStartFailures,
                    readinessRefreshTimedOut: &readinessRefreshTimedOut,
                    readinessRefreshes: &readinessRefreshes,
                    readinessRefresher: readinessRefresher,
                    nextReadinessRefreshAt: &nextReadinessRefreshAt
                )
                switch outcome {
                case .aborted:
                    return .aborted
                case .started(let info):
                    return .started(info)
                case .exhaustedRetries:
                    break recoveryLoop
                case .retrying:
                    break
                }
            }

            let pollInterval = TranscriptedConstants.dictationReadinessPollInterval
            if action == .refreshInputReadiness, startAttempts == 0,
               appState.sttRouter.isAwaitingInputReadinessAfterWake {
                let nextPoll = ProcessInfo.processInfo.systemUptime + Double(pollInterval) / 1_000_000_000
                await appState.sttRouter.waitForWakeInputReadiness(until: min(nextPoll, deadline))
            } else {
                try? await Task.sleep(nanoseconds: pollInterval)
            }
        }

        guard isDictating(), !Task.isCancelled else { return .aborted }
        readinessRefresher.cancel()

        let cleanupPlan = DictationRecordingStartFailurePolicy.cleanupPlan(for: "microphone_start_timeout")
        DiagnosticsTrail.record(
            logger: appState.logger,
            level: .error,
            engine: "dictation",
            event: "microphone_start_timeout",
            message: "Dictation recording failed to start within recovery budget",
            context: dictationContext(
                appState: appState,
                extra: [
                    "wait_ms": "\(Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000))",
                    "audio_device": appState.sttRouter.inputDeviceName,
                    "failure_kind": "microphone_start_timeout",
                    "start_plan": startReadinessProfile.name,
                    "is_recovering": "\(appState.sttRouter.isRecovering)",
                    "format_ready": "\(appState.sttRouter.inputFormatReady)",
                    "start_attempts": "\(startAttempts)",
                    "readiness_refreshes": "\(readinessRefreshes)",
                    "recovery_start_attempts": "\(recoveryStartAttempts)",
                    "forced_readiness_recoveries": "\(forcedReadinessRecoveries)"
                ]
            )
        )
        return .timedOut(
            TimedOutInfo(
                startAttempts: startAttempts,
                cleanupPlan: cleanupPlan,
                inputFormatReady: appState.sttRouter.inputFormatReady,
                routeContext: appState.sttRouter.dictationAudioRouteAnalyticsContext
            )
        )
    }

    fileprivate enum StartAttemptOutcome {
        case aborted
        case started(StartedInfo)
        case exhaustedRetries
        case retrying
    }

    fileprivate func performStartAttempt(
        appState: DictationSessionHost,
        isRecoveryAttempt: Bool,
        startedAt: TimeInterval,
        sessionStartTime: CFAbsoluteTime,
        isDictating: () -> Bool,
        onStartFailed: @escaping () async -> Void,
        onStartStageChanged: ((DictationMicrophoneStartStage) -> Void)?,
        onRecordingStarted: () -> Void,
        bluetoothFailures: inout DictationBluetoothStartFailures,
        startAttempts: inout Int,
        recoveryStartAttempts: inout Int,
        readyStartFailures: inout Int,
        readinessRefreshTimedOut: inout Bool,
        readinessRefreshes: inout Int,
        readinessRefresher: DictationReadinessRefreshRunner,
        nextReadinessRefreshAt: inout TimeInterval
    ) async -> StartAttemptOutcome {
        startAttempts += 1
        if isRecoveryAttempt {
            recoveryStartAttempts += 1
            readinessRefreshTimedOut = false
            DiagnosticsTrail.record(
                logger: appState.logger,
                level: .warning,
                engine: "dictation",
                event: "dictation_recording_recovery_start",
                message: "Dictation forcing one recovery recording start after stale readiness refreshes",
                context: dictationContext(
                    appState: appState,
                    extra: [
                        "attempt": "\(startAttempts)",
                        "readiness_refreshes": "\(readinessRefreshes)",
                        "is_recovering": "\(appState.sttRouter.isRecovering)",
                        "format_ready": "\(appState.sttRouter.inputFormatReady)"
                    ]
                )
            )
        }

        let engine = appState.sttRouter.parakeetEngine
        let input = appState.canShareMeetingMicWithDictation ? nil : engine.cachedInputDeviceSelection?.selectedInput
        let started = await startDictationAudioRecording(
            appState: appState,
            isRecoveryAttempt: isRecoveryAttempt,
            isCurrentSession: isDictating,
            onStartStageChanged: onStartStageChanged,
            onStartFailed: onStartFailed
        )
        guard !Task.isCancelled, isDictating() else {
            if started {
                await appState.sttRouter.stopRecording()
            }
            return .aborted
        }

        if started {
            // Show listening before the started-after-wait logs below.
            onRecordingStarted()
            appState.recordDictationStartedAfterWait()
            let waited = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
            let requestToRecordingMs = Int((CFAbsoluteTimeGetCurrent() - sessionStartTime) * 1000)
            if isRecoveryAttempt {
                appState.logger.log("DICTATION | started after forced recovery start and \(waited)ms wait (parakeet, \(appState.sttRouter.inputDeviceName))")
                DiagnosticsTrail.record(
                    logger: appState.logger,
                    engine: "dictation",
                    event: "dictation_started_after_wait",
                    message: "Dictation started after forcing a recovery recording start",
                    context: dictationContext(
                        appState: appState,
                        extra: [
                            "request_to_recording_ms": "\(requestToRecordingMs)",
                            "wait_ms": "\(waited)",
                            "start_attempts": "\(startAttempts)",
                            "readiness_refreshes": "\(readinessRefreshes)"
                        ]
                    )
                )
            } else {
                appState.logger.log("DICTATION | started after \(waited)ms wait (parakeet, \(appState.sttRouter.inputDeviceName))")
                DiagnosticsTrail.record(
                    logger: appState.logger,
                    engine: "dictation",
                    event: "dictation_started_after_wait",
                    message: "Dictation started after waiting for engine readiness",
                    context: dictationContext(
                        appState: appState,
                        extra: [
                            "request_to_recording_ms": "\(requestToRecordingMs)",
                            "wait_ms": "\(waited)",
                            "audio_device": appState.sttRouter.inputDeviceName,
                            "start_attempts": "\(startAttempts)",
                            "readiness_refreshes": "\(readinessRefreshes)"
                        ]
                    )
                )
            }
            return .started(
                StartedInfo(
                    isRecoveryAttempt: isRecoveryAttempt,
                    waitedMs: waited,
                    requestToRecordingMs: requestToRecordingMs,
                    startAttempts: startAttempts,
                    readinessRefreshes: readinessRefreshes
                )
            )
        }

        if bluetoothFailures.shouldStop(
            input: input,
            currentInput: appState.canShareMeetingMicWithDictation ? nil : engine.cachedInputDeviceSelection?.selectedInput,
            failure: engine.lastRecordingStartFailureReason
        ) {
            return .exhaustedRetries
        }

        if isRecoveryAttempt {
            readinessRefreshes = 0
            if readinessRefresher.start(appState: appState) {
                readinessRefreshes += 1
            }
            nextReadinessRefreshAt = ProcessInfo.processInfo.systemUptime + TranscriptedConstants.dictationReadinessRefreshInterval
        } else {
            readyStartFailures += 1
            DiagnosticsTrail.record(
                logger: appState.logger,
                level: .warning,
                engine: "dictation",
                event: "dictation_recording_retry",
                message: "Dictation microphone start failed; retrying",
                context: dictationContext(
                    appState: appState,
                    extra: [
                        "attempt": "\(startAttempts)",
                        "audio_device": appState.sttRouter.inputDeviceName,
                        "is_recovering": "\(appState.sttRouter.isRecovering)",
                        "format_ready": "\(appState.sttRouter.inputFormatReady)"
                    ]
                )
            )
            if !appState.sttRouter.isRecovering {
                if readinessRefresher.start(appState: appState) {
                    readinessRefreshes += 1
                }
                nextReadinessRefreshAt = ProcessInfo.processInfo.systemUptime + TranscriptedConstants.dictationReadinessRefreshInterval
            }
        }
        return .retrying
    }

    fileprivate func dictationContext(
        appState: DictationSessionHost,
        extra: [String: String] = [:]
    ) -> [String: String] {
        var context: [String: String] = [
            "audio_device": appState.sttRouter.inputDeviceName
        ]
        for (key, value) in appState.sttRouter.dictationAudioRouteAnalyticsContext {
            context[key] = value
        }
        for (key, value) in extra {
            context[key] = value
        }
        context.merge(telemetryContext) { current, _ in current }
        return context
    }
}

/// Runs the async `refreshInputReadiness` / `forceInputReadinessRecovery`
/// STTRouter calls the wait loop above kicks off, tracking a generation
/// counter so a superseded refresh can't clobber a newer one and exposing a
/// simple timeout check the loop consults each iteration.
@MainActor
private final class DictationReadinessRefreshRunner {
    private var task: Task<Void, Never>?
    private var epoch = SupersessionEpoch()
    private var operation: String?
    private var startedAt: TimeInterval?

    func start(appState: DictationSessionHost) -> Bool {
        start(operation: "refresh_input_readiness") {
            await appState.sttRouter.refreshInputReadiness()
        }
    }

    func startForcedRecovery(appState: DictationSessionHost, reason: String) -> Bool {
        if task != nil, operation != "force_input_recovery" {
            cancel()
        }
        return start(operation: "force_input_recovery") {
            await appState.sttRouter.forceInputReadinessRecovery(reason: reason)
        }
    }

    func cancelIfTimedOut(now: TimeInterval) -> DictationReadinessRefreshTimeout? {
        guard task != nil,
              DictationReadinessRefreshTimeoutPolicy.timedOut(startedAt: startedAt, now: now) else {
            return nil
        }

        let stale = DictationReadinessRefreshTimeout(
            operation: operation ?? "unknown",
            elapsed: now - (startedAt ?? now)
        )
        epoch.invalidate()
        task?.cancel()
        task = nil
        operation = nil
        startedAt = nil
        return stale
    }

    func cancel() {
        epoch.invalidate()
        task?.cancel()
        task = nil
        operation = nil
        startedAt = nil
    }

    private func start(
        operation operationName: String,
        _ body: @escaping @MainActor () async -> Void
    ) -> Bool {
        guard task == nil else { return false }
        let taskToken = epoch.begin()
        operation = operationName
        startedAt = ProcessInfo.processInfo.systemUptime
        task = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            guard self?.epoch.isCurrent(taskToken) == true else { return }
            await body()
            guard !Task.isCancelled else { return }
            guard self?.epoch.isCurrent(taskToken) == true else { return }
            self?.task = nil
            self?.operation = nil
            self?.startedAt = nil
        }
        return true
    }
}

private struct DictationReadinessRefreshTimeout {
    let operation: String
    let elapsed: TimeInterval
}
