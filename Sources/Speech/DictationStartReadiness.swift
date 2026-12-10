// DictationStartReadiness.swift
// How a dictation start prepares the process, decided purely from "was
// Transcripted the active app when the start was requested". The profile
// sets the App Nap assertion's label and whether a failed hotkey start may
// escalate to the bounded foreground-activation handshake. It deliberately
// carries no CoreAudio timeouts (see Sources/Speech/AGENTS.md). Nothing here
// changes the menu path or stopping a live session.

import Foundation

/// The readiness plan for one dictation start.
struct DictationStartReadinessProfile: Equatable {
    /// True when Transcripted was not the active app at start-request time.
    ///
    /// Sampled synchronously from `NSApp.isActive` in `startDictation`, so it
    /// means "was frontmost at the instant the start was requested", not
    /// "stays frontmost while the microphone opens". The menu path in
    /// particular calls `sourceApp?.activate` on the line before, handing
    /// focus back to the user's app — AppKit activation is asynchronous, so
    /// that start still samples as foreground and then loses the foreground
    /// moments later. That is the intended reading: what this stands in for
    /// is "the process was being used a moment ago", which is what decides
    /// whether App Nap has had a chance to demote it.
    let isBackgroundStart: Bool

    /// Whether this start may escalate to the bounded foreground-activation
    /// handshake after a native start failure. Only hotkey-originated starts
    /// may: a menu or overlay start is already foreground, and a start the
    /// user did not trigger from another app must never steal their focus.
    let allowsForegroundActivationEscalation: Bool

    /// Stable name for diagnostics/telemetry.
    var name: String { isBackgroundStart ? "background" : "foreground" }

    static let foreground = DictationStartReadinessProfile(
        isBackgroundStart: false,
        allowsForegroundActivationEscalation: false
    )
}

enum DictationStartReadinessPolicy {
    /// App Nap is a property of the process, not of the trigger: if
    /// Transcripted is not the active app when the start is requested, the
    /// background plan applies whichever way the start was requested. The
    /// trigger only decides whether the focus-stealing escalation is allowed.
    static func profile(
        triggerRawValue: String,
        isAppActive: Bool
    ) -> DictationStartReadinessProfile {
        guard !isAppActive else { return .foreground }
        return DictationStartReadinessProfile(
            isBackgroundStart: true,
            // `physical_key` is the only trigger a global hotkey emits.
            allowsForegroundActivationEscalation: triggerRawValue == DictationTrigger.physicalKey.rawValue
        )
    }
}

enum DictationMicrophoneStartStage: String {
    case openingMicrophone = "opening_microphone"
    case waitingForAudioRoute = "waiting_for_audio_route"
}

extension DictationStartReadinessPolicy {
    /// The context for `dictation_start_readiness_prepared`, one line per
    /// start saying how the process was prepared.
    ///
    /// `shortcut_mode` comes from the press itself, so it's only set when a
    /// shortcut started this take. The legacy shortcut preference can't say
    /// which physical key was pressed.
    ///
    /// Deliberately no "app nap suppressed" flag: the assertion is taken by
    /// the `isDictating` flip before this is logged, so it would read true
    /// on every line. `app_nap_holders` is the refcount, which does vary.
    static func preparedDiagnostics(
        triggerRawValue: String,
        isAppActive: Bool,
        profile: DictationStartReadinessProfile,
        appNapHolders: Int,
        shortcutMode: DictationShortcutMode?
    ) -> [String: String] {
        var extra = [
            "trigger": triggerRawValue,
            "app_active": "\(isAppActive)",
            "start_plan": profile.name,
            "app_nap_holders": "\(appNapHolders)",
            "activation_escalation_allowed": "\(profile.allowsForegroundActivationEscalation)"
        ]
        if let shortcutMode {
            extra["shortcut_mode"] = shortcutMode.rawValue
        }
        return extra
    }
}

/// The native microphone open, shared by the ready-engine fast start and
/// every attempt of the recovery wait loop. It reports the open as a pending
/// stage, picks the forced recovery start or the ordinary one, and offers
/// focus recovery only after a real native failure.
@MainActor
enum DictationNativeMicrophoneStart {
    static func run(
        isRecoveryAttempt: Bool,
        isCurrentSession: () -> Bool,
        onStartStageChanged: ((DictationMicrophoneStartStage) -> Void)?,
        onStartFailed: @escaping () async -> Void,
        startRecording: () async -> Bool,
        startRecordingRecoveryAttempt: () async -> Bool
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        // Stage reports never change the result: a late success still needs
        // the caller's cancellation cleanup to stop the microphone.
        if !Task.isCancelled, isCurrentSession() {
            onStartStageChanged?(.openingMicrophone)
        }
        let started = isRecoveryAttempt
            ? await startRecordingRecoveryAttempt()
            : await startRecording()
        if !started, !Task.isCancelled, isCurrentSession() {
            onStartStageChanged?(.waitingForAudioRoute)
        }
        if !started, !Task.isCancelled {
            await onStartFailed()
        }
        return started
    }
}

/// What a pending dictation start is waiting on. The raw values are the
/// `pending_stage` a #1743-style reporter pastes back from the debug log,
/// so they name a bug each: the permission prompt, the model warmup, the
/// audio-route recovery wait, or the CoreAudio open itself.
enum DictationPendingStartStage: String, CaseIterable {
    case idle = "idle"
    case startRequested = "start_requested"
    case awaitingMicrophonePermission = "awaiting_microphone_permission"
    case awaitingModelWarmup = "awaiting_model_warmup"
    case waitingForAudioRoute = "waiting_for_audio_route"
    case openingMicrophone = "opening_microphone"

    init(_ stage: DictationMicrophoneStartStage) {
        switch stage {
        case .openingMicrophone: self = .openingMicrophone
        case .waitingForAudioRoute: self = .waitingForAudioRoute
        }
    }
}

/// The pending start's current stage and when it entered it.
///
/// `end(now:)` reads the stage and resets it to idle in one step, so a
/// cancel diagnostic can't read the stage after teardown already reset it.
struct DictationPendingStartStageClock {
    private(set) var stage: DictationPendingStartStage = .idle
    private(set) var enteredAt: CFAbsoluteTime

    init(now: CFAbsoluteTime) {
        enteredAt = now
    }

    mutating func enter(_ stage: DictationPendingStartStage, now: CFAbsoluteTime) {
        self.stage = stage
        enteredAt = now
    }

    /// A stage reported by the native open. A late report from a cancelled
    /// or superseded start must not move the stage of the session now
    /// running.
    mutating func enterReported(
        _ stage: DictationMicrophoneStartStage,
        requestingSessionID: UUID,
        currentSessionID: UUID,
        isDictating: Bool,
        isCancelled: Bool,
        now: CFAbsoluteTime
    ) {
        guard isDictating, currentSessionID == requestingSessionID, !isCancelled else { return }
        enter(DictationPendingStartStage(stage), now: now)
    }

    /// The stage the start ended in and how long it sat there, then idle.
    mutating func end(now: CFAbsoluteTime) -> (stage: DictationPendingStartStage, msInStage: Int) {
        let ended = (stage: stage, msInStage: Int((now - enteredAt) * 1000))
        enter(.idle, now: now)
        return ended
    }
}

/// The reason string the App Nap assertion is held under, which is what
/// shows up in Activity Monitor and `powermetrics`.
///
/// A start names its readiness plan. `isDictating` also flips true at the
/// stop-finalization readmissions, which re-enter a retained recording
/// rather than opening the microphone. Those carry no plan, so once a
/// session ends the label goes back to "stop finalization" instead of
/// keeping the last start's name.
struct DictationProcessActivityLabel {
    static let stopFinalization = "stop finalization"

    private(set) var name = DictationStartReadinessProfile.foreground.name

    var reason: String { "Transcripted dictation capture (\(name))" }

    mutating func startingMicrophone(_ profile: DictationStartReadinessProfile) {
        name = profile.name
    }

    mutating func sessionEnded() {
        name = Self.stopFinalization
    }
}
