// ParakeetPinnedMicrophone.swift
// Dictation's pinned-device mic path. When the pinned-microphone switch is on
// and Apple voice processing is not requested, dictation records the selected
// input through `PinnedMicrophoneCapture` (a Core Audio IOProc on that one
// device) instead of `AVAudioEngine`. A fresh engine's input node binds the
// macOS default input before it can be pointed anywhere else, which pulls a
// Bluetooth headset into call mode even when the Mac mic is the one we want.
// Nothing here opens the default input.
//
// The seam into ParakeetEngine is deliberately small: startRecording asks
// `startPinnedDictationRecordingIfEnabled` after its shared reset, the stop
// path hands off to `stopPinnedDictationRecording`, and prewarm, readiness
// recovery, wake, config-change recovery, cancel and cleanup each take one
// early branch. Samples land in the same `pendingSamples` timeline as the
// engine tap, so transcription, recovery and persistence are unchanged.

@preconcurrency import AVFoundation
import CoreAudio
import Foundation
import TranscriptedCore

/// One pinned dictation recording. `delivery` closes the sample gate the same
/// way `ParakeetAudioStartCancellationState` does for the engine tap, so a
/// late callback can never append into the next recording.
final class ParakeetPinnedDictationRecording: @unchecked Sendable {
    let capture: PinnedMicrophoneCapture
    let selection: DictationInputDeviceSelection
    let delivery = ParakeetAudioStartCancellationState()
    /// Meters every buffer of this recording for the island's waveform.
    let levelWindow = DictationAudioLevelWindow()
    let channelCount: Int
    let sampleRate: Double
    /// Reset once the capture's start returns, so waiting for the start
    /// never counts as time the recorder was open.
    var startedUptime: TimeInterval
    /// Set on the main actor once Stop starts its drain. Wake, failure and
    /// device-loss handlers leave a stopping take alone so its tail is
    /// delivered and it isn't marked interrupted.
    var stopping = false

    init(
        capture: PinnedMicrophoneCapture,
        selection: DictationInputDeviceSelection,
        channelCount: Int = 0,
        sampleRate: Double = 0,
        startedUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        self.capture = capture
        self.selection = selection
        self.channelCount = channelCount
        self.sampleRate = sampleRate
        self.startedUptime = startedUptime
    }
}

private struct PreparedPinnedDictationMicrophone: @unchecked Sendable {
    let capture: PinnedMicrophoneCapture
    let selection: DictationInputDeviceSelection
    let format: AVAudioFormat
}

private enum PinnedDictationPrepareResult: @unchecked Sendable {
    case prepared(PreparedPinnedDictationMicrophone)
    case notNeeded
    case unavailable(String)
}

enum PinnedDictationWarmupDecision: Equatable {
    case skipEngineWarmup(engineRecordsBluetoothInput: Bool)
    case runEngineWarmup
    /// The system-input work coordinator timed out or its circuit is open.
    /// Callers must neither touch `AVAudioEngine.inputNode` (AirPods-safe)
    /// nor publish `inputFormatReady = true` (which would spin the readiness
    /// wait into another failing start every 100 ms).
    case systemInputBlocked
}

extension ParakeetEngine {
    /// Budget for the device lookup plus IOProc setup. Longer than a plain
    /// HAL read because it also starts the device.
    private static var pinnedDictationStartTimeout: UInt64 {
        TranscriptedConstants.systemInputOperationTimeout * 2
    }

    /// True when the pinned recorder may be used: the switch is on and Apple
    /// voice processing is not requested. Each start still picks the recorder
    /// or the engine for the mic it records
    /// (`PinnedDictationInputPolicy.recorderIsNeeded`).
    func usesPinnedDictationMicrophone() -> Bool {
        guard PinnedMicrophoneCapturePreferences.isEnabled() else { return false }
        // Apple voice processing only exists on the AVAudioEngine path.
        let voiceProcessingRequested = DictationVoiceProcessingRoutePolicy.isRequested(
            savedPreference: MicrophoneProcessingPreferences.isVoiceProcessingEnabled(),
            callAppRunning: CallAppMicrophoneSharingMonitor.shared.callAppRunning()
        )
        return !voiceProcessingRequested
    }

    /// Prewarm and readiness recovery when the engine warmup is skipped
    /// (`pinnedDictationSkipsEngineWarmup`). Readiness is simply marked; the
    /// start validates the device.
    func markPinnedDictationInputReady() {
        prewarmRetryTask?.cancel()
        prewarmRetryTask = nil
        prewarmRetryCount = 0
        scheduleInputDeviceNameRefresh()
        guard !recoveryState.inputFormatReady || recoveryState.isRecovering else { return }
        recoveryState.markFormatReady()
        publishRecoveryState()
    }

    /// The warmup decision plus whether the engine will record a Bluetooth
    /// macOS input (`PinnedDictationInputPolicy.engineRecordsBluetoothInput`),
    /// judged on one selection read. A blocked/open system-input circuit
    /// returns `.systemInputBlocked` so readiness neither touches the engine's
    /// input node (AirPods-safe) nor falsely publishes `inputFormatReady`.
    func pinnedDictationWarmupDecision() async -> PinnedDictationWarmupDecision {
        if Self.systemInputWorkCoordinator.circuitOpenError(
            operation: "pinned_dictation_warmup_decision"
        ) != nil {
            return .systemInputBlocked
        }
        let warmup = pinnedDictationWarmup
        do {
            let decision = try await Self.systemInputWorkCoordinator.run(
                operation: "pinned_dictation_warmup_decision",
                timeoutNanoseconds: TranscriptedConstants.systemInputOperationTimeout
            ) { () -> (Bool, Bool) in
                let selection = try? Self.pinnedDictationInputSelection()
                return (
                    warmup.skipsEngineWarmup(for: selection),
                    PinnedDictationInputPolicy.engineRecordsBluetoothInput(for: selection)
                )
            }
            return decision.0
                ? .skipEngineWarmup(engineRecordsBluetoothInput: decision.1)
                : .runEngineWarmup
        } catch {
            return .systemInputBlocked
        }
    }

    /// `pinnedDictationFellBackToEngine` (stored on ParakeetEngine) seen
    /// through its transitions.
    var pinnedDictationWarmup: PinnedDictationWarmupState {
        get { PinnedDictationWarmupState(fellBackToEngine: pinnedDictationFellBackToEngine) }
        set { pinnedDictationFellBackToEngine = newValue.fellBackToEngine }
    }

    /// Idle wake with the pinned switch on. Mirrors the idle route-change
    /// path: invalidate the dormant graph and validate on the next use,
    /// without stopping or rebuilding an engine (which would bind the input).
    func deferPinnedDictationInputReadinessAfterWake() {
        audioGraphGeneration += 1
        _ = cancelAudioWatchdog()
        isEnginePrewarmed = false
        prewarmRetryTask?.cancel()
        prewarmRetryTask = nil
        prewarmRetryCount = 0
        recoveryState.deferUntilNextUse(afterWake: true)
        publishRecoveryState()
    }

    /// Returns nil when the engine path should run instead: switch off, voice
    /// processing on, a route the engine can't hurt, or a device that can't be
    /// recorded this way. Otherwise returns whether the pinned recording
    /// started. Every Core Audio call runs on the timed system-input queue.
    func startPinnedDictationRecordingIfEnabled(
        owner: ParakeetAudioEngineQueueOwnerToken
    ) async -> Bool? {
        guard usesPinnedDictationMicrophone() else { return nil }
        let startedAt = CFAbsoluteTimeGetCurrent()

        let result: PinnedDictationPrepareResult
        do {
            result = try await Self.systemInputWorkCoordinator.run(
                operation: "pinned_dictation_prepare",
                timeoutNanoseconds: Self.pinnedDictationStartTimeout,
                cleanupAfterLateCompletion: { late in
                    if case let .prepared(prepared) = late { prepared.capture.stop() }
                }
            ) { () -> PinnedDictationPrepareResult in
                let selection: DictationInputDeviceSelection
                do {
                    selection = try Self.pinnedDictationInputSelection()
                } catch {
                    return .unavailable("selection: \(error.localizedDescription)")
                }
                guard PinnedDictationInputPolicy.recorderIsNeeded(for: selection) else {
                    return .notNeeded
                }
                let capture = PinnedMicrophoneCapture(
                    deviceID: selection.selectedInput.id,
                    configuration: .init(padsGapsWithSilence: false)
                )
                do {
                    let format = try capture.prepare()
                    return .prepared(PreparedPinnedDictationMicrophone(
                        capture: capture,
                        selection: selection,
                        format: format
                    ))
                } catch {
                    capture.stop()
                    return .unavailable("prepare: \(error.localizedDescription)")
                }
            }
        } catch let systemInputError as ParakeetSystemInputWorkError where systemInputError.isCircuitOpen {
            // Do not fall back to AVAudioEngine while the system-input circuit
            // is open: the engine's snapshot calls the exact same coordinator
            // and touching AVAudioEngine.inputNode would flip AirPods into call
            // mode for a guaranteed refusal. Fail closed instead.
            lastRecordingStartFailureReason = .audioEngineStartTimedOut
            reportWorkCircuitOpenIfNeeded(
                message: "Audio engine start was blocked by a prior timed operation",
                context: [
                    "attempt": "1",
                    "failure_kind": "audio_engine_work_circuit_open",
                    "start_mode": "normal",
                    "error": systemInputError.localizedDescription
                ].merging(systemInputError.boundedWorkContext) { _, diagnostic in diagnostic }
            )
            markFormatUnreadyAndPublish()
            schedulePrewarmRetry()
            return false
        } catch {
            AppLogger.transcription.warning("PARAKEET | pinned microphone setup timed out; using the audio engine", [
                "error": error.localizedDescription
            ])
            reportPinnedDictationEngineFallback(stage: "setup_timeout")
            return nil
        }

        let prepared: PreparedPinnedDictationMicrophone
        switch result {
        case .notNeeded:
            // The macOS input isn't a Bluetooth headset (or there's nothing
            // else to record), so the engine binds exactly what we'd pin.
            return nil
        case let .unavailable(reason):
            AppLogger.transcription.warning("PARAKEET | pinned microphone unavailable; using the audio engine", [
                "reason": reason
            ])
            reportPinnedDictationEngineFallback(stage: "unavailable")
            return nil
        case let .prepared(value):
            prepared = value
        }

        // Stop, cancel or wake may have run while the lookup was suspended.
        guard pinnedDictationStartIsCurrent(owner) else {
            stopPinnedCaptureOffMain(prepared.capture)
            return false
        }

        let recording = ParakeetPinnedDictationRecording(
            capture: prepared.capture,
            selection: prepared.selection,
            channelCount: Int(prepared.format.channelCount),
            sampleRate: prepared.format.sampleRate
        )
        let delivery = recording.delivery
        let levelWindow = recording.levelWindow
        // Both closures are formed here, on the main actor, like the engine
        // tap's; the capture calls them from its own queue.
        let bufferCallback: (AVAudioPCMBuffer) -> Void = { [weak self] buffer in
            self?.admitPinnedDictationBuffer(buffer, delivery: delivery, levelWindow: levelWindow)
        }
        let eventHandler: (PinnedMicrophoneCaptureEvent) -> Void = { [weak self, weak recording] event in
            Task { @MainActor in
                guard let self, let recording else { return }
                self.handlePinnedDictationEvent(event, recording: recording)
            }
        }
        let capture = prepared.capture
        let startError: String?
        do {
            startError = try await Self.systemInputWorkCoordinator.run(
                operation: "pinned_dictation_start",
                timeoutNanoseconds: Self.pinnedDictationStartTimeout,
                cleanupAfterLateCompletion: { _ in capture.stop() }
            ) { () -> String? in
                do {
                    try capture.start(bufferCallback: bufferCallback, eventHandler: eventHandler)
                    return nil
                } catch {
                    capture.stop()
                    return error.localizedDescription
                }
            }
        } catch let systemInputError as ParakeetSystemInputWorkError where systemInputError.isCircuitOpen {
            delivery.cancel()
            stopPinnedCaptureOffMain(capture)
            lastRecordingStartFailureReason = .audioEngineStartTimedOut
            reportWorkCircuitOpenIfNeeded(
                message: "Audio engine start was blocked by a prior timed operation",
                context: [
                    "attempt": "1",
                    "failure_kind": "audio_engine_work_circuit_open",
                    "start_mode": "normal",
                    "error": systemInputError.localizedDescription
                ].merging(systemInputError.boundedWorkContext) { _, diagnostic in diagnostic }
            )
            markFormatUnreadyAndPublish()
            schedulePrewarmRetry()
            return false
        } catch {
            startError = "start timed out: \(error.localizedDescription)"
        }
        if let startError {
            delivery.cancel()
            stopPinnedCaptureOffMain(capture)
            AppLogger.transcription.warning("PARAKEET | pinned microphone did not start; using the audio engine", [
                "error": startError
            ])
            reportPinnedDictationEngineFallback(stage: "start_failed")
            guard pinnedDictationStartIsCurrent(owner) else { return false }
            return nil
        }
        guard pinnedDictationStartIsCurrent(owner) else {
            delivery.cancel()
            stopPinnedCaptureOffMain(capture)
            return false
        }

        // A capture left by a start that lost its reset should never keep
        // appending next to this one.
        discardPinnedDictationRecording()
        recording.startedUptime = ProcessInfo.processInfo.systemUptime
        pinnedDictationRecording = recording
        pinnedDictationWarmup.recordRecorderStart()
        updateCachedInputDeviceSelection(prepared.selection)
        updateNativeSampleRate(prepared.format.sampleRate)
        isRecording = true
        if !recoveryState.inputFormatReady || recoveryState.isRecovering {
            recoveryState.markFormatReady()
            publishRecoveryState()
        }

        let startMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
        AppLogger.transcription.info("PARAKEET | recording started on the pinned microphone", [
            "backend": PinnedMicrophoneCapture.diagnosticBackendName,
            "reason": prepared.selection.reason.rawValue,
            "selectedTransport": prepared.selection.selectedInput.transport.rawValue,
            "defaultInputOverridden": "\(prepared.selection.didOverrideDefault)",
            "sampleRate": "\(prepared.format.sampleRate)",
            "channels": "\(prepared.format.channelCount)",
            "startMs": "\(startMs)"
        ])
        EventReporter.shared.capture(
            level: .info,
            engine: "parakeet",
            event: "pinned_microphone_recording_started",
            message: "Dictation started on the pinned microphone",
            context: [
                "backend": PinnedMicrophoneCapture.diagnosticBackendName,
                "reason": prepared.selection.reason.rawValue,
                "selected_input_class": DictationInputDeviceSelectionPolicy.deviceClass(
                    for: prepared.selection.selectedInput
                ),
                "default_input_overridden": "\(prepared.selection.didOverrideDefault)",
                "start_ms": "\(startMs)"
            ]
        )
        return true
    }

    private func pinnedDictationStartIsCurrent(_ owner: ParakeetAudioEngineQueueOwnerToken) -> Bool {
        ownsAudioEngineQueue(owner) && !isShuttingDown && !Task.isCancelled && !isRecording
    }

    /// `AudioDeviceStop` and `DestroyIOProcID` can block on a slow driver.
    private func stopPinnedCaptureOffMain(_ capture: PinnedMicrophoneCapture) {
        Task.detached(priority: .userInitiated) { capture.stop() }
    }

    /// The engine path this falls back to opens the macOS input first, so a
    /// Bluetooth default goes back into call mode. Counted so a rise shows up.
    /// Also turns engine warmup back on until the recorder next starts.
    private func reportPinnedDictationEngineFallback(stage: String, extra: [String: String] = [:]) {
        pinnedDictationWarmup.recordEngineFallback()
        EventReporter.shared.capture(
            level: .warning,
            engine: "parakeet",
            event: "pinned_microphone_fell_back_to_engine",
            message: "Pinned dictation microphone unavailable; using the audio engine",
            context: extra.merging(["stage": stage]) { _, new in new }
        )
    }

    /// Scores the last speed-only pinned take once its transcript is known
    /// (`PinnedDictationSpeedPath`). Called once per transcription; a take
    /// with no pending mark, or an outcome that says nothing about the mic,
    /// changes nothing.
    func scorePendingPinnedSpeedPathTake(text: String?, emptyReason: DictationEmptyTranscriptionReason?) {
        guard let take = pendingPinnedSpeedPathTake else { return }
        pendingPinnedSpeedPathTake = nil
        guard !Task.isCancelled,
              let outcome = PinnedDictationSpeedPath.outcome(
                  text: text,
                  emptyReason: emptyReason,
                  heldSeconds: take.heldSeconds,
                  audioSeconds: take.audioSeconds,
                  micSentOnlyDigitalSilence: lastRecordingWasDigitalSilence
              ) else { return }
        let result = PinnedDictationSpeedPath.record(outcome, for: take.input)
        guard result.turnedOffNow else { return }
        AppLogger.transcription.warning("PARAKEET | pinned microphone takes kept coming out empty; this mic uses the audio engine now", [
            "emptyTakes": "\(result.state.emptyTakesInARow)",
            "channels": "\(take.channelCount)",
            "sampleRate": "\(take.sampleRate)",
            "gaps": "\(take.gaps)",
            "droppedCallbacks": "\(take.droppedCallbacks)"
        ])
        reportPinnedDictationEngineFallback(stage: "empty_takes", extra: take.reportContext)
    }

    /// Runs on the capture's queue. Same admission as the engine tap in
    /// `installTapAndStartEngine`: rate-aware append, capacity trim, first
    /// sample and truncation events, and level metering of every buffer.
    func admitPinnedDictationBuffer(
        _ buffer: AVAudioPCMBuffer,
        delivery: ParakeetAudioStartCancellationState,
        levelWindow: DictationAudioLevelWindow
    ) {
        guard delivery.canDeliverSamples,
              let monoSamples = MicrophoneDownmix.monoSamples(from: buffer) else { return }
        let frameLength = monoSamples.count
        guard frameLength > 0 else { return }
        let channelCount = buffer.format.channelCount
        let effectiveSampleRate = ParakeetTapSampleRatePolicy.effectiveSampleRate(
            bufferSampleRate: buffer.format.sampleRate
        )
        let hasNonZeroSignal = ParakeetSampleSignalPolicy.hasNonZeroSignal(monoSamples)
        let sampleArrivalTime = CFAbsoluteTimeGetCurrent()
        let admitted = pendingSamplesLock.withLock { () -> (firstSample: Bool, droppedSeconds: Double)? in
            guard delivery.canDeliverSamples else { return nil }
            nativeSampleRate = effectiveSampleRate
            let firstSample = !didReceiveAudioSamples
            didReceiveAudioSamples = true
            if hasNonZeroSignal { didReceiveNonZeroAudioSamples = true }
            lastAudioSampleAt = sampleArrivalTime
            if firstAudioSampleAt == nil { firstAudioSampleAt = sampleArrivalTime }
            pendingSamples.append(monoSamples, sampleRate: effectiveSampleRate)
            previewSink?.append(monoSamples, sampleRate: effectiveSampleRate)
            var droppedSeconds = 0.0
            let capacitySeconds = Double(TranscriptedConstants.audioBufferCapacitySeconds)
            if pendingSamples.totalDurationSeconds > capacitySeconds + 1 {
                let dropped = pendingSamples.trimToLatest(durationSeconds: capacitySeconds)
                if !didReportPendingSampleTruncation {
                    didReportPendingSampleTruncation = true
                    droppedSeconds = dropped
                }
            }
            return (firstSample, droppedSeconds)
        }
        guard let admitted else { return }

        if admitted.firstSample {
            let startToFirstSampleMs = audioStartReferenceTime.map {
                Int((CFAbsoluteTimeGetCurrent() - $0) * 1000)
            }
            Task { @MainActor in
                var context = [
                    "sample_rate": "\(effectiveSampleRate)",
                    "channels": "\(channelCount)",
                    "frames": "\(frameLength)",
                    "sample_signal_started": "\(hasNonZeroSignal)",
                    "backend": PinnedMicrophoneCapture.diagnosticBackendName
                ]
                if let startToFirstSampleMs {
                    context["start_to_first_sample_ms"] = "\(startToFirstSampleMs)"
                }
                EventReporter.shared.capture(level: .info, engine: "parakeet", event: "audio_samples_detected",
                    message: "Audio samples started flowing",
                    context: context)
            }
        }

        if admitted.droppedSeconds > 0 {
            let droppedSeconds = admitted.droppedSeconds
            Task { @MainActor in
                EventReporter.shared.capture(
                    level: .warning,
                    engine: "parakeet",
                    event: "audio_buffer_truncated",
                    message: "Recording exceeded the audio buffer capacity; oldest audio was dropped",
                    context: [
                        "dropped_seconds": String(format: "%.1f", droppedSeconds),
                        "capacity_seconds": "\(Int(TranscriptedConstants.audioBufferCapacitySeconds))",
                    ]
                )
            }
        }

        // Every buffer counts toward the waveform; a reading comes about 25
        // times a second and takes one hop to the main actor.
        guard let reading = levelWindow.add(buffer) else { return }
        Task { @MainActor [weak self] in
            guard delivery.canDeliverSamples else { return }
            self?.audioLevels.update(reading)
        }
    }

    private func handlePinnedDictationEvent(
        _ event: PinnedMicrophoneCaptureEvent,
        recording: ParakeetPinnedDictationRecording
    ) {
        guard pinnedDictationRecording === recording, isRecording, !recording.stopping else { return }
        switch event {
        case let .gap(seconds, _):
            AppLogger.transcription.info("PARAKEET | pinned microphone resumed after a gap", [
                "gapSeconds": String(format: "%.2f", seconds)
            ])
        case let .restarted(trigger):
            AppLogger.transcription.warning("PARAKEET | pinned microphone restarted on the same device", [
                "trigger": trigger.rawValue
            ])
            EventReporter.shared.capture(
                level: .warning,
                engine: "parakeet",
                event: "pinned_microphone_restarted",
                message: "Pinned dictation microphone restarted on the same device",
                context: ["trigger": trigger.rawValue]
            )
        case .deviceLost:
            Task { @MainActor [weak self] in
                await self?.replacePinnedDictationMicrophone(recording, because: .deviceLost)
            }
        case .silentInput:
            // Exact zeros also come from a mic muted on purpose. Only the
            // closed MacBook's own mic is known dead; moving off a muted mic
            // would record someone who chose not to be heard.
            let deviceID = recording.capture.deviceID
            let current = [cachedInputDeviceSelection?.selectedInput, recording.selection.selectedInput]
                .compactMap { $0 }
                .first { $0.id == deviceID }
            guard let current,
                  DictationInputDeviceSelectionPolicy.isLidMicrophone(current),
                  MacLidState.isClosed() else {
                AppLogger.transcription.info("PARAKEET | pinned microphone is silent; keeping it")
                reportPinnedDictationSilentInput(selection: recording.selection, action: "kept")
                return
            }
            Task { @MainActor [weak self] in
                await self?.replacePinnedDictationMicrophone(recording, because: .silentInput)
            }
        case let .failed(message):
            AppLogger.transcription.error("PARAKEET | pinned microphone failed", ["error": message])
            interruptPinnedDictationRecording(recording, reason: "capture_failed")
        }
    }

    /// The Settings "Microphone" choice (`MicrophoneChoicePreferences`):
    /// the automatic pick, then PinnedDictationInputPolicy: a mic the user
    /// chose (over any macOS input), or a wired/USB mic on a Mac without a
    /// built-in one, instead of the Bluetooth headset. Runs on the
    /// system-input work queue.
    ///
    /// A Bluetooth headset that is the macOS input is skipped unless the user
    /// chose "Same as macOS Sound settings". The meetings-only "use the macOS
    /// input" setting (`MeetingMicrophonePreferences`) is hidden while this
    /// recorder is on and does not apply: following it put dictation back on
    /// the engine and the headset mic, the call-mode garble this path exists
    /// to prevent.
    nonisolated private static func pinnedDictationInputSelection(
        excludingDeviceID: AudioDeviceID? = nil
    ) throws -> DictationInputDeviceSelection {
        let microphoneChoice = MicrophoneChoicePreferences.choice()
        // A closed MacBook's own mic is listed but hears nothing.
        let lidClosed = MacLidState.isClosed()
        // The excluded mic (the one that just died or went silent) is left
        // out before ranking, so a Studio Display mic beats the AirPods default.
        return try PinnedDictationInputPolicy.pinnedSelection(
            followsMacOSInput: microphoneChoice == .macOSInput,
            chosenUID: microphoneChoice.deviceUID,
            lidClosed: lidClosed,
            excludingDeviceID: excludingDeviceID,
            automaticSelection: { prefersBuiltInBluetoothInput in
                try CoreAudioInputDeviceLookup.preferredDictationInputSelection(
                    prefersBuiltInBluetoothInput: prefersBuiltInBluetoothInput,
                    lidClosed: lidClosed,
                    excludingDeviceID: excludingDeviceID
                )
            },
            availableInputs: { try CoreAudioInputDeviceLookup.availableInputDevices() }
        )
    }

    enum PinnedDictationReplacementCause: String {
        case deviceLost = "device_lost"
        case silentInput = "silent_input"
    }

    /// The pinned device went away (unplugged USB mic, disconnected headset),
    /// or it delivers only exact zeros (a closed MacBook's mic). Pick again
    /// without that device and keep recording into this dictation. A lost
    /// device gets a few tries while the HAL settles; a silent one keeps
    /// recording where it is if nothing else can hear the user.
    private func replacePinnedDictationMicrophone(
        _ recording: ParakeetPinnedDictationRecording,
        because cause: PinnedDictationReplacementCause
    ) async {
        guard pinnedDictationRecording === recording, isRecording, !recording.stopping else { return }
        let capture = recording.capture
        let failedDeviceID = capture.deviceID
        let attempts = cause == .deviceLost ? 3 : 1
        var switched: DictationInputDeviceSelection?
        for attempt in 0..<attempts {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard pinnedDictationRecording === recording, isRecording else { return }
            }
            switched = try? await Self.systemInputWorkCoordinator.run(
                operation: "pinned_dictation_switch_device",
                timeoutNanoseconds: Self.pinnedDictationStartTimeout
            ) { () -> DictationInputDeviceSelection? in
                guard let selection = try? Self.pinnedDictationInputSelection(
                    excludingDeviceID: failedDeviceID
                ), selection.selectedInput.id != failedDeviceID else { return nil }
                do {
                    try capture.switchDevice(to: selection.selectedInput.id)
                    return selection
                } catch {
                    return nil
                }
            }
            guard pinnedDictationRecording === recording, isRecording else { return }
            if switched != nil { break }
        }
        guard let switched else {
            if cause == .deviceLost {
                interruptPinnedDictationRecording(recording, reason: "device_lost")
            } else {
                AppLogger.transcription.warning("PARAKEET | pinned microphone is silent and no other input is available")
                reportPinnedDictationSilentInput(selection: recording.selection, action: "kept")
            }
            return
        }
        updateCachedInputDeviceSelection(switched)
        AppLogger.transcription.info("PARAKEET | pinned microphone moved to another input", [
            "cause": cause.rawValue,
            "reason": switched.reason.rawValue,
            "selectedTransport": switched.selectedInput.transport.rawValue
        ])
        if cause == .silentInput {
            reportPinnedDictationSilentInput(selection: recording.selection, action: "switched")
        }
        EventReporter.shared.capture(
            level: .info,
            engine: "parakeet",
            event: "pinned_microphone_device_switched",
            message: "Pinned dictation microphone moved to another input",
            context: ["reason": switched.reason.rawValue]
        )
    }

    private func reportPinnedDictationSilentInput(
        selection: DictationInputDeviceSelection,
        action: String
    ) {
        EventReporter.shared.capture(
            level: .warning,
            engine: "parakeet",
            event: "pinned_microphone_silent_input",
            message: "Pinned dictation microphone delivered only silence",
            context: [
                "selected_input_class": DictationInputDeviceSelectionPolicy.deviceClass(
                    for: selection.selectedInput
                ),
                "action": action
            ]
        )
    }

    /// Ends a pinned recording that can't continue. Everything already heard
    /// is kept for the recovery prompt, the same as a wake interruption.
    func interruptPinnedDictationRecording(
        _ recording: ParakeetPinnedDictationRecording,
        reason: String
    ) {
        // The stop in flight already owns teardown and delivery.
        guard pinnedDictationRecording === recording, !recording.stopping else { return }
        recording.delivery.cancel()
        pinnedDictationRecording = nil
        let capture = recording.capture
        Task.detached(priority: .userInitiated) { capture.stop() }
        let wasRecording = isRecording
        if wasRecording {
            preserveCurrentRecordingBuffersForRecovery()
            isRecording = false
            audioLevel = 0
            interruptRecordingPreservingRecoveredTimeline()
        }
        // A wake is routine; a capture that failed or lost its device with
        // nowhere to go is a real failure worth a Sentry event.
        EventReporter.shared.capture(
            level: reason == "system_wake" ? .warning : .error,
            engine: "parakeet",
            event: "recording_interrupted",
            message: "Pinned dictation microphone could not continue",
            context: [
                "reason": reason,
                "was_recording": "\(wasRecording)",
                "mic_backend": PinnedMicrophoneCapture.diagnosticBackendName
            ]
        )
    }

    /// User stop for the pinned path. Delivers the words captured just before
    /// Stop, then releases the device. Recording state stays set until the
    /// drain finishes so wake and route handlers still see a pinned take
    /// (and never reach the engine path); `stopping` makes them leave it be.
    /// A driver stuck in the drain gets the start's budget; after that the
    /// take keeps what already arrived and its late tail is dropped.
    func stopPinnedDictationRecording() async {
        guard let recording = pinnedDictationRecording else { return }
        // Before the drain: it only delivers audio captured before Stop.
        let stoppedUptime = ProcessInfo.processInfo.systemUptime
        let capture = recording.capture
        await ParakeetPinnedDictationStopSequence.run(
            markStopping: { recording.stopping = true },
            drain: {
                (try? await Self.systemInputWorkCoordinator.run(
                    operation: "pinned_dictation_stop",
                    timeoutNanoseconds: Self.pinnedDictationStartTimeout
                ) { capture.finishAndDrain() }) != nil
            },
            cancelDelivery: { recording.delivery.cancel() },
            isStillActive: { self.pinnedDictationRecording === recording },
            stopCaptureOffMain: { self.stopPinnedCaptureOffMain(capture) },
            onDrainTimedOut: {
                EventReporter.shared.capture(
                    level: .error,
                    engine: "parakeet",
                    event: "pinned_microphone_stop_timed_out",
                    message: "Pinned dictation microphone did not finish stopping in time",
                    context: [
                        "backend": PinnedMicrophoneCapture.diagnosticBackendName,
                        "timeout_ms": "\(Self.pinnedDictationStartTimeout / 1_000_000)"
                    ]
                )
            },
            commitStoppedRecording: { drained in
                self.pinnedDictationRecording = nil
                let segments = self.pendingSamplesLock.withLock { self.pendingSamples.drain() }
                for segment in segments {
                    self.recoveredRecordingTimeline.append(segment.samples, sampleRate: segment.sampleRate)
                }
                self.isRecording = false
                self.audioLevel = 0
                guard drained else { return }
                let diagnostics = capture.diagnostics
                let stoppedDuration = self.recoveredRecordingTimeline.totalDurationSeconds
                AppLogger.transcription.info("PARAKEET | pinned recording stopped", [
                    "seconds": String(format: "%.1f", stoppedDuration),
                    "restarts": "\(diagnostics.restarts)",
                    "gaps": "\(diagnostics.gaps)",
                    "droppedCallbacks": "\(diagnostics.droppedCallbacks)"
                ])
                if PinnedDictationInputPolicy.recorderIsSpeedOnly(for: recording.selection) {
                    self.pendingPinnedSpeedPathTake = PinnedDictationSpeedPathTake(
                        input: recording.selection.selectedInput,
                        channelCount: recording.channelCount,
                        sampleRate: recording.sampleRate,
                        restarts: diagnostics.restarts,
                        gaps: diagnostics.gaps,
                        droppedCallbacks: diagnostics.droppedCallbacks,
                        heldSeconds: stoppedUptime - recording.startedUptime,
                        audioSeconds: stoppedDuration
                    )
                }
            }
        )
    }

    /// Cancel and cleanup: drop the recording without delivering its tail.
    func discardPinnedDictationRecording() {
        guard let recording = pinnedDictationRecording else { return }
        recording.delivery.cancel()
        pinnedDictationRecording = nil
        let capture = recording.capture
        Task.detached(priority: .userInitiated) { capture.stop() }
    }
}
