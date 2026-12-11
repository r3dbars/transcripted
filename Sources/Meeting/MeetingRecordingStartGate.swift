import Foundation

struct MeetingRecordingStartDecision: Equatable {
    let canStart: Bool
    let errorMessage: String?
    let failureReason: String?
    let missingPermissions: [String]
    let systemAudioPermissionCheckWasInconclusive: Bool
    /// The user was told system audio is off and chose to record only their
    /// mic. The recording must not warn them about it again.
    let recordsMicOnlyByChoice: Bool
    /// "Turn It On" got no answer from macOS. The system-audio tap still
    /// runs and can raise the macOS allow box, so the start needs the
    /// permission-dialog budget.
    let mayRaiseSystemAudioPermissionPrompt: Bool
    /// False when the user picked "Record Just My Mic". The recording then
    /// never builds the system-audio tap: no silent track, and no macOS box
    /// right after they said they only want their mic.
    let capturesSystemAudio: Bool

    init(
        canStart: Bool,
        errorMessage: String?,
        failureReason: String?,
        missingPermissions: [String],
        systemAudioPermissionCheckWasInconclusive: Bool = false,
        recordsMicOnlyByChoice: Bool = false,
        mayRaiseSystemAudioPermissionPrompt: Bool = false,
        capturesSystemAudio: Bool = true
    ) {
        self.canStart = canStart
        self.errorMessage = errorMessage
        self.failureReason = failureReason
        self.missingPermissions = missingPermissions
        self.systemAudioPermissionCheckWasInconclusive = systemAudioPermissionCheckWasInconclusive
        self.recordsMicOnlyByChoice = recordsMicOnlyByChoice
        self.mayRaiseSystemAudioPermissionPrompt = mayRaiseSystemAudioPermissionPrompt
        self.capturesSystemAudio = capturesSystemAudio
    }

    static let allowed = MeetingRecordingStartDecision(
        canStart: true,
        errorMessage: nil,
        failureReason: nil,
        missingPermissions: []
    )

    func markingSystemAudioPermissionCheckInconclusive() -> MeetingRecordingStartDecision {
        MeetingRecordingStartDecision(
            canStart: canStart,
            errorMessage: errorMessage,
            failureReason: failureReason,
            missingPermissions: missingPermissions,
            systemAudioPermissionCheckWasInconclusive: true
        )
    }
}

enum MeetingRecordingStartGate {
    /// Show the audio-only recovery action only for an observed missing grant,
    /// never for a silent or timed-out permission probe.
    static func shouldOfferSystemAudioPermissionRecovery(
        missingPermissions: [String] = [],
        explicitSystemAudioPermissionDenialObserved: Bool = false
    ) -> Bool {
        missingPermissions == ["system_audio_recording"]
            || explicitSystemAudioPermissionDenialObserved
    }

    /// Show the Microphone Settings action only for an observed missing grant,
    /// never for a Bluetooth mic that failed to become ready.
    static func shouldOfferMicrophonePermissionRecovery(
        missingPermissions: [String] = [],
        explicitMicrophonePermissionDenialObserved: Bool = false
    ) -> Bool {
        missingPermissions == ["microphone"]
            || explicitMicrophonePermissionDenialObserved
    }

    static func evaluate(
        microphoneGranted: Bool,
        systemAudioRecordingGranted: Bool
    ) -> MeetingRecordingStartDecision {
        let missingPermissions = [
            microphoneGranted ? nil : "microphone",
            systemAudioRecordingGranted ? nil : "system_audio_recording"
        ].compactMap { $0 }

        guard !missingPermissions.isEmpty else {
            return .allowed
        }

        switch missingPermissions {
        case ["microphone", "system_audio_recording"]:
            return MeetingRecordingStartDecision(
                canStart: false,
                errorMessage: "Turn on Microphone and System Audio Recording before recording a meeting.",
                failureReason: "microphone_and_system_audio_recording",
                missingPermissions: missingPermissions
            )
        case ["microphone"]:
            return MeetingRecordingStartDecision(
                canStart: false,
                errorMessage: "Turn on Microphone access in System Settings before recording a meeting.",
                failureReason: "microphone",
                missingPermissions: missingPermissions
            )
        case ["system_audio_recording"]:
            return MeetingRecordingStartDecision(
                canStart: false,
                errorMessage: "Turn on System Audio Recording before recording a meeting.",
                failureReason: "system_audio_recording",
                missingPermissions: missingPermissions
            )
        default:
            return MeetingRecordingStartDecision(
                canStart: false,
                errorMessage: "Turn on the required permissions in System Settings before recording a meeting.",
                failureReason: "permissions",
                missingPermissions: missingPermissions
            )
        }
    }

    /// The user heard that system audio is off and picked "Record Just My Mic".
    /// Records the mic alone, without the system-audio tap.
    static let micOnlyByChoice = MeetingRecordingStartDecision(
        canStart: true,
        errorMessage: nil,
        failureReason: nil,
        missingPermissions: [],
        recordsMicOnlyByChoice: true,
        capturesSystemAudio: false
    )

    /// "Turn It On", but macOS gave no answer. Keep the tap: it is the last
    /// way to bring up the macOS box. Don't warn about silence, since the
    /// user may still say no. See `mayRaiseSystemAudioPermissionPrompt`.
    static let turnOnWithoutMacOSAnswer = MeetingRecordingStartDecision(
        canStart: true,
        errorMessage: nil,
        failureReason: nil,
        missingPermissions: [],
        recordsMicOnlyByChoice: true,
        mayRaiseSystemAudioPermissionPrompt: true
    )

    /// A ScreenCaptureKit probe can be inconclusive even when the user has not
    /// denied access. Keep that distinct from the missing-permission copy so a
    /// transient macOS audio-service failure never tells the user to toggle a
    /// permission we did not actually observe as denied.
    static func systemAudioVerificationUnavailable() -> MeetingRecordingStartDecision {
        MeetingRecordingStartDecision(
            canStart: false,
            errorMessage: "Transcripted couldn't verify System Audio Recording because macOS didn't finish the check. Try recording again. If it keeps happening, confirm System Audio Recording is on in System Settings.",
            failureReason: "system_audio_recording_check_unavailable",
            missingPermissions: [],
            systemAudioPermissionCheckWasInconclusive: true
        )
    }

    /// If a cached grant survived an inconclusive preflight, a later capture
    /// service error is not proof that the user revoked access. Strip only the
    /// permission-specific blame from that start failure; ordinary mic, stream,
    /// and timeout errors keep their more precise copy.
    static func captureFailureMessage(
        _ rawMessage: String,
        systemAudioPermissionCheckWasInconclusive: Bool,
        explicitSystemAudioPermissionDenialObserved: Bool = false
    ) -> String {
        // A typed denial from the actual capture attempt outranks the earlier
        // inconclusive preflight. Keep the direct Settings recovery copy.
        guard !explicitSystemAudioPermissionDenialObserved else { return rawMessage }
        guard systemAudioPermissionCheckWasInconclusive else { return rawMessage }

        let normalized = rawMessage.lowercased()
        let blamesSystemAudioPermission = normalized.contains("system audio")
            && (
                normalized.contains("system settings")
                    || normalized.contains("enable system audio recording")
                    || normalized.contains("permission")
            )
        guard blamesSystemAudioPermission else { return rawMessage }

        return "System audio didn't start after macOS returned an inconclusive access check. Try recording again. If it keeps happening, quit and reopen Transcripted."
    }
}

/// Decides what a start does when macOS says Transcripted can't record
/// system audio. macOS shows its own allow box only while the decision is
/// still open; after Don't Allow the meeting starts on the mic and the Notch
/// island asks about call audio while it records, every meeting.
enum MeetingSystemAudioAccessFlow {
    enum Outcome: String, Equatable {
        case recordBothSides = "both_sides"
        /// "Turn It On", then no answer from macOS. Records with the tap on.
        case turnOnWithoutMacOSAnswer = "turn_on_without_macos_answer"
        /// Mic only for now while the island asks about call audio. Never
        /// remembered: the next meeting asks again, since recording both
        /// sides is the point of the app.
        case recordMicOnlyAskingWhileRecording = "mic_only_asking_while_recording"

        var startDecision: MeetingRecordingStartDecision {
            switch self {
            case .recordBothSides: return .allowed
            case .recordMicOnlyAskingWhileRecording: return MeetingRecordingStartGate.micOnlyByChoice
            case .turnOnWithoutMacOSAnswer: return MeetingRecordingStartGate.turnOnWithoutMacOSAnswer
            }
        }
    }

    /// `isUndetermined` true = macOS hasn't asked yet. `requestAccess` shows
    /// the macOS box and returns the answer (nil = no answer).
    @MainActor
    static func resolve(
        isUndetermined: Bool,
        requestAccess: @MainActor () async -> Bool?
    ) async -> Outcome {
        guard isUndetermined else { return .recordMicOnlyAskingWhileRecording }
        switch await requestAccess() {
        case .some(true):
            return .recordBothSides
        case .some(false):
            // Don't Allow in the macOS box is the answer. Asking our own
            // question again right after it reads as a loop (found on
            // hardware), so record the mic and let the island ask.
            return .recordMicOnlyAskingWhileRecording
        case .none:
            // No answer yet; the tap may still bring the box back.
            return .turnOnWithoutMacOSAnswer
        }
    }
}

/// Remembers "Record Just My Mic" after macOS said no, so the question isn't
/// asked on every meeting. Forgotten as soon as macOS's answer changes.
enum MeetingMicOnlyChoicePreference {
    static let key = "meetingSystemAudioMicOnlyChosen"

    static func isRemembered(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: key)
    }

    /// Call with every fresh macOS answer. Only a still-denied answer keeps
    /// a choice remembered by an earlier build.
    static func reconcile(
        isDenied: Bool,
        defaults: UserDefaults = .standard
    ) {
        if !isDenied {
            defaults.removeObject(forKey: key)
        }
    }
}

/// What a recording says about system audio once it ends.
enum MeetingMicOnlyRecordingPolicy {
    /// True when system audio was actually heard. Otherwise false
    /// ("unverified"), except when there is no claim to make and the library
    /// shouldn't flag it: the user chose mic only, so nothing was expected,
    /// or macOS confirmed System Audio Recording access, so the silence was a
    /// quiet Mac (an in-person meeting, a remote side that never spoke). The
    /// live notice already stays hidden in that second case; the saved file
    /// used to say "System audio unverified" anyway. A call playing that the
    /// tap can't hear still marks the meeting degraded on its own path.
    static func systemAudioSignalEvidence(
        observed: Bool,
        micOnlyByChoice: Bool,
        accessConfirmedByMacOS: Bool = false
    ) -> Bool? {
        if observed { return true }
        return micOnlyByChoice || accessConfirmedByMacOS ? nil : false
    }
}
