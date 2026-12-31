import Foundation

/// User-facing diagnostic copy for system-audio capture status changes.
///
/// The copy mapping is keyed on a Foundation-pure `Case` so it can be
/// unit-tested in the fast-test runner without pulling the
/// AVFoundation/AppKit/CoreAudio-heavy `Audio` module that defines
/// `SystemAudioStatus`. The thin `SystemAudioStatus` overload lives in
/// `MeetingSystemAudioStatusCopy+SystemAudioStatus.swift` (app build only) and
/// forwards each case here, so the two paths stay byte-for-byte aligned.
enum MeetingSystemAudioStatusCopy {
    /// Foundation-pure mirror of `SystemAudioStatus`'s cases.
    enum Case: Equatable {
        case unknown
        case healthy
        case reconnecting
        case silent
        case failed
    }

    static func message(for status: Case) -> String {
        switch status {
        case .unknown:
            return "System audio status reset"
        case .healthy:
            return "System audio capture is healthy"
        case .reconnecting:
            return "System audio capture is reconnecting"
        case .silent:
            return "System audio capture is silent"
        case .failed:
            return "System audio capture failed"
        }
    }
}

/// A recording-scoped, aggregate-only warning latch for system-audio loss.
///
/// The latch deliberately survives a successful reconnect or explicit prompt
/// dismissal so diagnostics and the saved artifact remain labeled as degraded.
/// The normal recording strip stays quiet; only actionable interruption or
/// failure states use the separate prompt UI. No audio, transcript, device, or
/// app identity is retained in this state.
struct MeetingSystemAudioDegradationWarning: Equatable {
    enum Cause: Equatable {
        case interruption
        case silence
        case failure
        case startFailure
        case unverified
        /// The tap heard only silence for a sustained stretch, after its own
        /// reconnects, while another app kept playing: the call is probably
        /// not being recorded. A real loss, so it degrades the saved capture.
        case unheardPlayback
    }

    enum Phase: Equatable {
        case recovering
        case degraded
        case recovered

        var diagnosticName: String {
            switch self {
            case .recovering: return "recovering"
            case .degraded: return "degraded"
            case .recovered: return "recovered"
            }
        }
    }

    /// Minted on a warning transition and carried through acknowledgement and UI refresh.
    let occurrenceID = UUID()
    let cause: Cause
    let phase: Phase
    private(set) var isPromptDismissed: Bool
    /// True once an interruption or failure has been observed at any point
    /// in this recording. `cause` is overwritten on every status transition,
    /// so an interruption followed by prolonged silence ends with
    /// `cause == .silence`; the saved-capture degraded stamp must not lose
    /// the earlier real degradation because of that.
    var observedNonSilenceCause: Bool = false

    var shouldPresentPrompt: Bool {
        cause != .silence && !isPromptDismissed
    }

    /// Whether the saved capture health should be marked degraded for this
    /// recording. Silence alone is legitimate (the remote side went quiet)
    /// and stays visible via `system_status`; only an interruption or
    /// failure, at any point in the recording, degrades the saved artifact.
    var degradesSavedCapture: Bool {
        (cause != .silence && cause != .unverified) || observedNonSilenceCause
    }

    func dismissingPrompt() -> MeetingSystemAudioDegradationWarning {
        var dismissed = self
        dismissed.isPromptDismissed = true
        return dismissed
    }
}

enum MeetingSystemAudioDegradationPolicy {
    /// The tap reports healthy at setup, before it delivers any buffers.
    /// A silent buffer can also mean denied access. Wait for signal.
    static func reconcilingStartFailure(
        current: MeetingSystemAudioDegradationWarning?,
        signalObserved: Bool
    ) -> MeetingSystemAudioDegradationWarning {
        let phase: MeetingSystemAudioDegradationWarning.Phase = signalObserved ? .recovered : .degraded
        if let current, current.cause == .startFailure, current.phase == phase { return current }
        return MeetingSystemAudioDegradationWarning(
            cause: .startFailure, phase: phase,
            isPromptDismissed: current?.isPromptDismissed ?? false,
            observedNonSilenceCause: true
        )
    }

    /// A quiet recording is not a failure, but users must know when this
    /// recording has never received system signal. Dismissal acknowledges the
    /// uncertainty; only actual PCM evidence resolves it. Real failures win.
    static func reconcilingSignalVerification(
        current: MeetingSystemAudioDegradationWarning?,
        signalVerified: Bool,
        shouldWarn: Bool,
        isRecording: Bool
    ) -> MeetingSystemAudioDegradationWarning? {
        guard isRecording else { return nil }
        if signalVerified { return current?.cause == .unverified ? nil : current }
        guard shouldWarn else { return current }
        if let current, current.cause != .silence { return current }
        return MeetingSystemAudioDegradationWarning(
            cause: .unverified, phase: .degraded, isPromptDismissed: false,
            observedNonSilenceCause: current?.degradesSavedCapture ?? false
        )
    }

    /// The call is playing but the tap hears silence. This is a loss whether
    /// or not earlier signal verified the recording, so it replaces an
    /// unverified or silence notice. An interruption or failure already on
    /// screen keeps its own copy.
    ///
    /// When real signal returns there are two cases. If it came back only
    /// after a new tap or output (`playbackLossConfirmed`), the call really
    /// was lost: the notice moves to recovered and the saved capture stays
    /// degraded. If the same tap heard it, the call was just quiet (a lobby,
    /// nobody talking): the notice goes away and nothing is degraded, unless
    /// an earlier interruption already degraded this meeting.
    static func reconcilingUnheardPlayback(
        current: MeetingSystemAudioDegradationWarning?,
        notHearingPlayback: Bool,
        playbackLossConfirmed: Bool = false,
        isRecording: Bool
    ) -> MeetingSystemAudioDegradationWarning? {
        guard isRecording else { return nil }
        guard notHearingPlayback else {
            guard let current, current.cause == .unheardPlayback, current.phase != .recovered else {
                return current
            }
            guard playbackLossConfirmed || current.observedNonSilenceCause else { return nil }
            // A quiet call after an earlier interruption keeps the earlier
            // degraded mark, but there is no "call audio is back" to announce.
            return MeetingSystemAudioDegradationWarning(
                cause: .unheardPlayback,
                phase: .recovered,
                isPromptDismissed: current.isPromptDismissed || !playbackLossConfirmed,
                observedNonSilenceCause: true
            )
        }
        if let current {
            switch current.cause {
            case .unheardPlayback where current.phase != .recovered:
                return current
            case .interruption where current.phase == .recovering, .failure where current.phase != .recovered:
                return current
            default:
                break
            }
        }
        // `observedNonSilenceCause` remembers whether something before this
        // notice already degraded the meeting, so a false alarm can't undo it.
        return MeetingSystemAudioDegradationWarning(
            cause: .unheardPlayback,
            phase: .degraded,
            isPromptDismissed: false,
            observedNonSilenceCause: current?.degradesSavedCapture ?? false
        )
    }

    /// A "can't hear the call" report still open when the meeting stops
    /// wasn't confirmed either way. The likeliest cause is the end of a call
    /// (the others left, the call app kept its output running, the user
    /// pressed Stop), so it only marks the saved meeting degraded when the
    /// loss was confirmed, something else already degraded it, or it went
    /// unheard long enough that a finished call no longer explains it.
    static let unresolvedUnheardDegradeSeconds: TimeInterval = 5 * 60

    static func degradesSavedCaptureAtStop(
        _ warning: MeetingSystemAudioDegradationWarning?,
        didLosePlayback: Bool,
        unheardSeconds: TimeInterval
    ) -> Bool {
        guard let warning else { return false }
        guard warning.cause == .unheardPlayback, warning.phase != .recovered else {
            return warning.degradesSavedCapture
        }
        return didLosePlayback
            || warning.observedNonSilenceCause
            || unheardSeconds >= unresolvedUnheardDegradeSeconds
    }

    static func next(
        current: MeetingSystemAudioDegradationWarning?,
        status: MeetingSystemAudioStatusCopy.Case,
        isRecording: Bool
    ) -> MeetingSystemAudioDegradationWarning? {
        guard isRecording else { return nil }

        if current?.cause == .startFailure, current?.phase == .degraded { return current }
        switch status {
        case .unknown:
            // Unknown is a transient/reset state, not proof that an already
            // observed degradation recovered. Keep the recording-scoped latch.
            return current
        case .healthy:
            guard let current else { return nil }
            // Buffers flowing proves neither signal nor that the tap hears
            // the playing call; only the signal checks clear these.
            if current.phase == .recovered || current.cause == .unverified || current.cause == .unheardPlayback { return current }
            return MeetingSystemAudioDegradationWarning(
                cause: current.cause,
                phase: .recovered,
                isPromptDismissed: current.isPromptDismissed,
                observedNonSilenceCause: current.degradesSavedCapture
            )
        case .reconnecting:
            if current?.cause == .interruption, current?.phase == .recovering { return current }
            return MeetingSystemAudioDegradationWarning(
                cause: .interruption,
                phase: .recovering,
                isPromptDismissed: false,
                observedNonSilenceCause: true
            )
        case .silent:
            if current?.cause == .unverified || current?.cause == .unheardPlayback { return current }
            if current?.cause == .silence, current?.phase == .degraded { return current }
            return MeetingSystemAudioDegradationWarning(
                cause: .silence,
                phase: .degraded,
                isPromptDismissed: false,
                observedNonSilenceCause: current?.degradesSavedCapture ?? false
            )
        case .failed:
            if current?.cause == .failure, current?.phase == .degraded { return current }
            return MeetingSystemAudioDegradationWarning(
                cause: .failure,
                phase: .degraded,
                isPromptDismissed: false,
                observedNonSilenceCause: true
            )
        }
    }
}

enum MeetingSystemAudioPromptPolicy {
    /// How long a "call audio is back" notice stays up before it hides on
    /// its own. It's good news with nothing to decide, so it shows only OK
    /// and never waits for a click.
    private static let recoveredAutoHideSeconds: Double = 4

    static func shouldPresentSystemAudioPrompt(
        warning: MeetingSystemAudioDegradationWarning?,
        hasAudioInactivityWarning: Bool
    ) -> Bool {
        warning?.shouldPresentPrompt == true && !hasAudioInactivityWarning
    }

    static func allowsSplit(inactivity: MeetingAudioInactivityWarning?,
                            systemAudio: MeetingSystemAudioDegradationWarning?, routeActive: Bool) -> Bool {
        inactivity == nil && !routeActive
            && !shouldPresentSystemAudioPrompt(warning: systemAudio, hasAudioInactivityWarning: false)
    }

    /// Whether the prompt for this warning offers Keep Recording and
    /// End & Transcribe. A recovered warning only informs.
    static func offersActions(for warning: MeetingSystemAudioDegradationWarning) -> Bool {
        warning.phase != .recovered
    }

    /// Seconds before the prompt hides itself, or nil when it waits for
    /// the user. Hiding goes through the normal acknowledgement, so the
    /// saved meeting keeps its degraded mark.
    static func autoHideSeconds(for warning: MeetingSystemAudioDegradationWarning) -> Double? {
        offersActions(for: warning) ? nil : recoveredAutoHideSeconds
    }
}

enum MeetingSystemAudioDegradationCopy {
    static func title(for warning: MeetingSystemAudioDegradationWarning) -> String {
        switch (warning.cause, warning.phase) {
        case (.unverified, _):
            return "Can't confirm call audio"
        case (.unheardPlayback, .recovered):
            return "Call audio is back"
        case (.unheardPlayback, _):
            return "Can't hear the call"
        case (.interruption, .recovering):
            return "Call audio cut out"
        case (.interruption, .recovered):
            return "Call audio is back"
        case (.silence, .recovered):
            return "Call audio is back"
        case (.startFailure, .recovered):
            return "Call audio started"
        case (.startFailure, _):
            return "Recording only your mic"
        case (.failure, .recovered):
            return "Call audio is back"
        case (.failure, _):
            return "Lost call audio"
        case (.silence, _):
            return "The call is silent"
        case (.interruption, .degraded):
            return "Call audio cut out"
        }
    }

    static func detail(for warning: MeetingSystemAudioDegradationWarning) -> String {
        switch (warning.cause, warning.phase) {
        case (.unverified, _):
            return "Your mic is recording. Check call audio access."
        case (.unheardPlayback, .recovered):
            return "A few seconds may be missing."
        case (.unheardPlayback, _):
            // A quiet call reads the same from here, so "if". The mic is the
            // one track still working, and it hears a call on speakers.
            return "No call sound is reaching Transcripted. If people are talking, use speakers so your mic can hear them."
        case (.interruption, .recovering):
            return "Reconnecting. Your mic is still recording."
        case (.interruption, .recovered):
            return "A few seconds may be missing."
        case (.startFailure, .recovered):
            return "The start of the call may be missing."
        case (.startFailure, _):
            return "Call audio didn't start. You may miss the other people."
        case (.silence, .recovered), (.failure, .recovered):
            return "A few seconds may be missing."
        case (.failure, _):
            return "Your mic is still recording. Part of the call will be missing."
        case (.silence, _):
            return "Your mic is still recording."
        case (.interruption, .degraded):
            return "Your mic is still recording. Some of the call may be missing."
        }
    }

    static func accessibilityLabel(for warning: MeetingSystemAudioDegradationWarning) -> String {
        "\(title(for: warning)). \(detail(for: warning))"
    }
}

/// A live microphone warning, as the overlay sees it. The first four are
/// Core's `CaptureRouteStabilizationOutcome` (the one bounded input-route
/// stabilization attempt), owned here so UI modules don't name it.
enum MeetingRouteWarning: Equatable {
    case notNeeded
    case switchedToBuiltIn
    case builtInUnavailable
    case switchFailed
    /// The meeting started on call audio alone because the mic had not
    /// delivered a frame by the start deadline. Capture keeps retrying it,
    /// and the warning goes away on its own once the mic is heard.
    case micNotHeardAtStart

    /// `warning_kind` on `meeting_capture_route_warning_shown`.
    var telemetryKind: String {
        self == .micNotHeardAtStart ? "mic_not_heard_at_start" : "bluetooth_route_unstable"
    }
}

/// Words for the microphone warning. Short: the pill shows one detail line.
enum MeetingRouteWarningCopy {
    static func title(for warning: MeetingRouteWarning) -> String {
        warning == .micNotHeardAtStart
            ? "Your mic isn't coming through"
            : "Bluetooth mic is dropping out"
    }

    static func detail(for warning: MeetingRouteWarning) -> String {
        switch warning {
        case .micNotHeardAtStart:
            return "Still trying it. Call audio keeps recording."
        case .switchedToBuiltIn:
            return "Switched to the Mac's mic. Sound still plays in your headphones."
        case .builtInUnavailable, .switchFailed:
            return "Pick the Mac's mic in System Settings."
        case .notNeeded:
            return "Still recording."
        }
    }
}
