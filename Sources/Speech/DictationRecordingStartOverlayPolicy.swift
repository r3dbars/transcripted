import Foundation

struct DictationRecordingStartOverlayPolicy {
    enum Plan: Equatable {
        case skipLoadingAndStartRecording
        case showLoadingWhileWaiting
    }

    static func plan(isRecovering: Bool, inputFormatReady: Bool) -> Plan {
        if !isRecovering, inputFormatReady {
            return .skipLoadingAndStartRecording
        }
        return .showLoadingWhileWaiting
    }
}

struct DictationRecordingStartLifecyclePolicy {
    enum StopDecision: Equatable {
        case cancelPendingStart
        case stopRecording
        case ignoreInactive
    }

    static func stopDecision(
        isLoadingOverlay: Bool,
        isListeningOverlay: Bool,
        hasStartupTask: Bool,
        hasRecordingStartTask: Bool,
        sttIsRecording: Bool
    ) -> StopDecision {
        if !sttIsRecording, (isLoadingOverlay || hasStartupTask || hasRecordingStartTask) {
            return .cancelPendingStart
        }

        if isListeningOverlay || sttIsRecording {
            return .stopRecording
        }

        return .ignoreInactive
    }
}

/// Where a Stop request for an active take goes, once repeat stops are fenced.
enum DictationStopRoute: Equatable {
    /// A hotkey ended a start still warming up: say why nothing was recorded.
    case cancelPendingStartAfterEarlyRelease
    case cancelPendingStart
    /// Nothing is recording. `showStillFinishing` answers a press that lands
    /// while the last take is still transcribing, so the hotkey isn't silent.
    case ignore(showStillFinishing: Bool)
    /// Stop arrived before the mic captured anything and no audio was kept.
    case captureNotStarted
    /// Stop the take, including one whose audio survived a device recovery.
    case stopRecording

    static let stillFinishingMessage = "Still finishing the last dictation. Try again in a moment."

    static func route(
        stopDecision: DictationRecordingStartLifecyclePolicy.StopDecision,
        trigger: DictationTrigger,
        isFinishingPreviousTake: @autoclosure () -> Bool,
        isRecording: @autoclosure () -> Bool,
        hasRecoverableRecording: @autoclosure () -> Bool
    ) -> DictationStopRoute {
        switch stopDecision {
        case .cancelPendingStart:
            return trigger == .physicalKey ? .cancelPendingStartAfterEarlyRelease : .cancelPendingStart
        case .ignoreInactive:
            return .ignore(showStillFinishing: isFinishingPreviousTake())
        case .stopRecording:
            // Audio kept through a device recovery still goes to transcription
            // instead of the mic-start failure path.
            guard isRecording() || hasRecoverableRecording() else { return .captureNotStarted }
            return .stopRecording
        }
    }
}

/// Admission fence for the one stop/checkpoint/transcribe/deliver chain that
/// owns a dictation session. Repeated Stop calls cannot cancel or overwrite
/// the first chain while its durable WAV write is still in flight.
struct DictationStopFinalizationGate {
    private(set) var admittedSessionID: UUID?

    mutating func admit(sessionID: UUID) -> Bool {
        guard admittedSessionID != sessionID else { return false }
        admittedSessionID = sessionID
        return true
    }

    mutating func reset() {
        admittedSessionID = nil
    }
}

struct DictationStartAvailabilityPolicy {
    // Also shown while a meeting is still starting, so it can't say "saving".
    static let meetingFinishingMessage = "The meeting is starting or stopping. Try dictation again in a moment."
    static func unavailableReason(
        hasActiveMeetingCapture: Bool,
        canShareMeetingMic: Bool,
        isSpeakerReviewPending: Bool
    ) -> String? {
        // Active meeting capture is a supported source: dictation borrows the
        // meeting mic stream instead of opening another audio graph. During
        // finalization that stream is no longer safe to borrow, so wait for
        // teardown instead of starting a competing audio graph.
        if hasActiveMeetingCapture, !canShareMeetingMic {
            return meetingFinishingMessage
        }
        _ = isSpeakerReviewPending
        return nil
    }
}

struct DictationRecordingStartFailureCleanupPlan: Equatable {
    let outcome: String
    let resetRuntimeSessionToIdle: Bool
    let resetSpeechEngine: Bool
    let hardResetSpeechEngine: Bool
    let reportBeforeCleanup: Bool
    let reportRuntimeStall: Bool
}

struct DictationRecordingStartFailurePolicy {
    static func cleanupPlan(for failureKind: String) -> DictationRecordingStartFailureCleanupPlan {
        let isMicStartTimeout = failureKind == "microphone_start_timeout"
        return DictationRecordingStartFailureCleanupPlan(
            outcome: failureKind,
            resetRuntimeSessionToIdle: true,
            resetSpeechEngine: true,
            hardResetSpeechEngine: isMicStartTimeout,
            reportBeforeCleanup: isMicStartTimeout,
            reportRuntimeStall: false
        )
    }
}

struct DictationMicrophoneTimeoutPresentationPolicy {
    static func message(
        deviceName: String,
        startAttempts: Int,
        inputFormatReady: Bool,
        routeContext: [String: String] = [:]
    ) -> String {
        if isBluetoothFallbackRoute(routeContext) {
            return "Built-in mic unavailable. Choose another input."
        }

        if startAttempts > 0, inputFormatReady {
            return "Mic didn't start. Try again or choose another input."
        }

        return "Selected mic unavailable. Choose another input."
    }

    private static func isBluetoothFallbackRoute(_ context: [String: String]) -> Bool {
        let selectedInputClass = context["selected_input_class"] ?? context["input_device_class"]

        return context["selection_overrode_default"] == "true"
            && context["selection_reason"] == "preferredBuiltInForBluetoothHeadset"
            && context["default_input_class"] == "bluetooth"
            && context["default_output_class"] == "bluetooth"
            && selectedInputClass == "built_in"
    }
}

/// What to tell a user whose own hotkey ended a dictation session before the
/// microphone finished opening — the single message emitted by
/// `DictationSessionController.cancelPendingDictationStartAfterEarlyRelease`.
///
/// "Mic wasn't ready yet" is the right line when a start was genuinely still
/// working, and the wrong one in the case #1743 turned out to be. That
/// reporter had Push to Talk configured and was tapping the key rather than
/// holding it, so every session ended a few milliseconds after it began. His
/// own logs closed it: three failures at 76ms, 22ms and 72ms, each with the
/// input format already reported ready. Because the message named the
/// microphone as the thing at fault, he swapped built-in for USB mics,
/// suspected his machine's EDR software, and spent five days on a setting.
///
/// So below `shortTapThresholdMs`, in Push to Talk, the key was tapped and
/// the microphone had nothing to do with it — say that instead. The threshold
/// sits well above an observed tap (tens of milliseconds) and well below a
/// deliberate hold, so a real stalled start still gets the honest line.
///
/// Hands-free is deliberately excluded. Its second press arrives through the
/// same branch, but a press that fast is a double-tap, and telling someone to
/// hold a key they are meant to press twice would be worse than saying
/// nothing specific at all.
struct DictationEarlyReleasePresentationPolicy {
    /// Under this, a Push to Talk release is a tap, not a hold.
    static let shortTapThresholdMs = 250

    static let microphoneNotReadyMessage = "Mic wasn't ready yet. Nothing was recorded. Try again."
    static let shortTapMessage = "Hold the key while you speak. Push to Talk records until you let go."
    /// The start was waiting on macOS's microphone prompt, not on the mic:
    /// letting go to click Allow is expected, so say what comes next.
    static let awaitingPermissionMessage = "Allow microphone access, then press the key again."

    static func message(
        shortcutMode: DictationShortcutMode?,
        pendingForMs: Int,
        pendingStage: DictationPendingStartStage? = nil
    ) -> String {
        if pendingStage == .awaitingMicrophonePermission { return awaitingPermissionMessage }
        return blamesMicrophone(shortcutMode: shortcutMode, pendingForMs: pendingForMs)
            ? microphoneNotReadyMessage
            : shortTapMessage
    }

    /// True when the user is told "Mic wasn't ready": a Hands-Free second
    /// press, a mode we don't know (UI retry), or a Push to Talk release at or
    /// past `shortTapThresholdMs`. False for a tapped Push to Talk key, and
    /// for a release while the microphone permission prompt was up.
    static func blamesMicrophone(
        shortcutMode: DictationShortcutMode?,
        pendingForMs: Int,
        pendingStage: DictationPendingStartStage? = nil
    ) -> Bool {
        if pendingStage == .awaitingMicrophonePermission { return false }
        return !(shortcutMode == .pushToTalk && pendingForMs < shortTapThresholdMs)
    }
}

/// The diagnostics event for a hotkey that ended a start before the mic was
/// ready. It is the line behind the error the user sees.
struct DictationEarlyReleaseCancelReport: Equatable {
    static let engine = "dictation"
    static let event = "dictation_cancelled_before_microphone_ready"
    // Deliberately not "push-to-talk release": Tap to toggle (and a
    // tap-kept take) stops on a press, and that press reaches here too.
    static let message = "Dictation hotkey ended the session before the microphone finished opening"
    /// `.error`, not `.info`: only `.error` events reach the reliability
    /// counter (PostHog) and Sentry. The user asked to dictate, saw an error,
    /// and lost the attempt, the same as `microphone_start_timeout`.
    static let level: EventLevel = .error

    /// Sentry gets this event only when the user saw "Mic wasn't ready", the
    /// same split `DictationEarlyReleasePresentationPolicy` makes for the
    /// message. A tapped Push to Talk key (under 250 ms) was told to hold the
    /// key; it isn't a mic failure, and it was most of Sentry issue 2J's
    /// volume. It still goes out as `.error`, so the local log, the
    /// reliability packet and PostHog's `reliability_failure_observed` count
    /// are the same for every early release.
    static func forwardsToSentry(
        shortcutMode: DictationShortcutMode?,
        pendingForMs: Int,
        pendingStage: DictationPendingStartStage? = nil
    ) -> Bool {
        DictationEarlyReleasePresentationPolicy.blamesMicrophone(
            shortcutMode: shortcutMode,
            pendingForMs: pendingForMs,
            pendingStage: pendingStage
        )
    }

    /// `pending_for_ms` is how long the start had been running when the
    /// hotkey ended it (seconds means a stalled mic open, ~100 ms means a quick
    /// tap beat a normal start, see #1743). `pending_stage` says what that
    /// time went to. `duration_ms` repeats `pending_for_ms` for older readers.
    static func context(
        trigger: String,
        shortcutMode: DictationShortcutMode?,
        pendingForMs: Int,
        pendingStage: String,
        stagePendingForMs: Int,
        startPlan: String,
        appActive: Bool
    ) -> [String: String] {
        [
            "trigger": trigger,
            // Matches the session outcome, and is a key the analytics registry
            // allows for `reliability_failure_observed`.
            "failure_kind": "microphone_not_ready",
            "shortcut_mode": shortcutMode?.rawValue ?? "unknown",
            "pending_for_ms": "\(pendingForMs)",
            "duration_ms": "\(pendingForMs)",
            "pending_stage": pendingStage,
            "stage_pending_for_ms": "\(stagePendingForMs)",
            "start_plan": startPlan,
            "app_active": "\(appActive)",
        ]
    }
}

struct DictationActiveTaskCancellationPlan: Equatable {
    let cancelStreamingTask: Bool
    let cancelSpeechEngine: Bool
}

enum DictationActiveTaskCancellationPolicy {
    static func plan(
        cancelRecording: Bool,
        recordingStartWasInFlight: Bool,
        sttIsRecording: Bool,
        sttIsTranscribing: Bool,
        discardsRetainedRecording: Bool = false,
        hasRecoverableRecording: Bool = false
    ) -> DictationActiveTaskCancellationPlan {
        DictationActiveTaskCancellationPlan(
            // Cancellation is cooperative: queued work can exit immediately,
            // while native inference retains its busy state until it returns.
            cancelStreamingTask: true,
            // An explicit discard (Esc) after the mic stopped, while the stop
            // waits on the model or its WAV, also drops the audio still in
            // memory. Kept there, it would refuse every new take and Quit
            // after its WAV is deleted.
            cancelSpeechEngine: cancelRecording
                && !sttIsTranscribing
                && (sttIsRecording || recordingStartWasInFlight
                    || (discardsRetainedRecording && hasRecoverableRecording))
        )
    }
}

/// The first decisions of a dictation stop request, in order. The steps are
/// the controller's real checks; tests run them with fakes.
///
/// 1. No session running: ignore.
/// 2. A hands-free key press after this take already stopped asks for the
///    next take, not another stop.
/// 3. A repeat stop for the session that's already finalizing returns here.
///    Only `.proceed` goes on to the loading-state decision
///    (`DictationStopRoute`). While the first stop waits for the model the
///    overlay can look like a pending start again, and reading a repeat as
///    "cancel pending start" would throw away its saved audio.
@MainActor
enum DictationStopRequestRouting {
    enum Route: Equatable {
        case ignoreNotDictating
        case rememberedAsNextStart
        case ignoreAlreadyFinalizing
        case proceed
    }

    struct Steps {
        var isDictating: @MainActor () -> Bool
        var rememberHandsFreePressAsNextStart: @MainActor () -> Bool
        var isAlreadyFinalizing: @MainActor () -> Bool
    }

    static func route(
        trigger: DictationTrigger,
        shortcutMode: DictationShortcutMode?,
        _ steps: Steps
    ) -> Route {
        guard steps.isDictating() else { return .ignoreNotDictating }
        if trigger == .physicalKey,
           shortcutMode == .handsFree,
           steps.rememberHandsFreePressAsNextStart() {
            return .rememberedAsNextStart
        }
        if steps.isAlreadyFinalizing() { return .ignoreAlreadyFinalizing }
        return .proceed
    }
}

/// "Transcribe captured audio" after an interrupted recording readmits the
/// same retained recording into the stop path. The interrupted stop may
/// still be writing or cleaning up its WAV checkpoint, so the readmission
/// waits for that first, then checks the session still owns the recording,
/// and only then resets the stop fence.
@MainActor
enum DictationInterruptedAudioReadmission {
    enum Outcome: Equatable {
        case superseded
        case audioGone
        case readmitted
    }

    struct Steps {
        var waitForInterruptedCheckpoint: @MainActor () async -> Void
        /// Same session as the interruption, and no new take running.
        var stillOwnsRecording: @MainActor () -> Bool
        var hasRecoverableRecording: @MainActor () -> Bool
        var audioGone: @MainActor () -> Void
        var resetStopFence: @MainActor () -> Void
        /// Puts the take back in the listening state the stop pipeline admits.
        var readmit: @MainActor () -> Void
        /// The stop pipeline on the kept audio.
        var stop: @MainActor () -> Void
        /// The mic is already closed, so leave the listening pill right away
        /// instead of waiting for the saved copy to finish writing.
        var afterStop: @MainActor () -> Void
    }

    static func run(_ steps: Steps) async -> Outcome {
        await steps.waitForInterruptedCheckpoint()
        guard steps.stillOwnsRecording() else { return .superseded }
        guard steps.hasRecoverableRecording() else {
            steps.audioGone()
            return .audioGone
        }
        steps.resetStopFence()
        steps.readmit()
        steps.stop()
        steps.afterStop()
        return .readmitted
    }
}

/// What every successful microphone start does once the open lands, from the
/// ready-engine fast path and from the recovery wait loop alike.
///
/// The start handle is dropped first: a stale handle makes a later Push to
/// Talk release during a mid-session device recovery read as "cancel pending
/// start", which throws away the audio the engine kept instead of
/// transcribing it. `dictation_started` is only counted here, after the open
/// succeeded.
@MainActor
enum DictationRecordingStarted {
    struct Steps {
        var clearStartHandle: @MainActor () -> Void
        var recordStarted: @MainActor () -> Void
        var playStartCue: @MainActor () -> Void
        var installSessionTimeout: @MainActor () -> Void
    }

    static func finish(_ steps: Steps) {
        steps.clearStartHandle()
        steps.recordStarted()
        steps.playStartCue()
        steps.installSessionTimeout()
    }
}

/// The ready-engine fast start: open the microphone right away, and fall
/// back to the recovery wait loop when the open fails.
///
/// A start the user already ended (released the key, cancelled) gets
/// neither: a late success is stopped so the microphone doesn't stay open,
/// and a late failure doesn't start a wait nobody asked for.
@MainActor
enum DictationFastStart {
    enum Outcome: Equatable {
        case started
        case fellBackToWait
        case abandoned
    }

    struct Steps {
        var openMicrophone: @MainActor () async -> Bool
        var isStillWanted: @MainActor () -> Bool
        var stopLateRecording: @MainActor () async -> Void
        var started: @MainActor () -> Void
        var fallBackToWait: @MainActor () async -> Void
    }

    static func run(_ steps: Steps) async -> Outcome {
        let opened = await steps.openMicrophone()
        guard !Task.isCancelled, steps.isStillWanted() else {
            if opened {
                await steps.stopLateRecording()
            }
            return .abandoned
        }
        if opened {
            steps.started()
            return .started
        }
        await steps.fallBackToWait()
        return .fellBackToWait
    }
}
