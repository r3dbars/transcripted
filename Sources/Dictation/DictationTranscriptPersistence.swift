import Foundation

/// Measures the writer itself, independently of Auto Enter and MainActor publication.
struct DictationTranscriptPersistenceResult: Sendable {
    let saved: SavedDictationTranscript?
    let failureError: Error?
    let startedAt: CFAbsoluteTime
    let finishedAt: CFAbsoluteTime
    /// Verified by the save worker so publication never stats a remote volume on main.
    var artifactVerified = false
    /// Text committed, but the requested audio is still in its private checkpoint.
    /// Retrying this outcome must archive audio only, never append the text again.
    var pendingAudioRetention: DictationStoppedAudioRecovery? = nil

    var audioRetentionFailureMessage: String? {
        pendingAudioRetention == nil ? nil
            : "Your text is saved. The recording is safe locally, but couldn't be moved to your save location. Check storage, then Retry saving audio."
    }

    var failureMessage: String? {
        guard failureError != nil else { return nil }
        return "Transcripted couldn't save a local copy of this dictation. Check your save location and available disk space."
    }

    static func measure(
        now: () -> CFAbsoluteTime = CFAbsoluteTimeGetCurrent,
        save: () throws -> SavedDictationTranscript
    ) -> Self {
        let startedAt = now()
        do {
            let saved = try save()
            return Self(saved: saved, failureError: nil, startedAt: startedAt, finishedAt: now())
        } catch {
            return Self(saved: nil, failureError: error, startedAt: startedAt, finishedAt: now())
        }
    }
}

enum DictationSessionCompletionPolicy {
    static func canPublish(sessionID: UUID, currentSessionID: UUID, isDictating: Bool, cancelled: Bool) -> Bool {
        sessionID == currentSessionID && isDictating && !cancelled
    }
}

struct DictationSessionCapCompletionTelemetry {
    let delivery: DictationDelivery
    let failureKind: String?
}

enum DictationSessionCapCompletionTelemetryPolicy {
    static func snapshot(saveSucceeded: Bool) -> DictationSessionCapCompletionTelemetry {
        DictationSessionCapCompletionTelemetry(
            delivery: saveSucceeded ? .savedWithoutPaste : .failed,
            failureKind: saveSucceeded ? nil : "markdown_save_failed"
        )
    }

    /// The `dictation_completed` properties for a take the cap saved. Delivery
    /// comes from the save result, so a failed save never claims a saved one,
    /// and the cap never auto-sends.
    static func completionProperties(
        saveSucceeded: Bool,
        durationBucket: String,
        trigger: String,
        wordCountBucket: String
    ) -> [String: String] {
        let telemetry = snapshot(saveSucceeded: saveSucceeded)
        var properties: [String: String] = [
            "delivery": telemetry.delivery.rawValue,
            "auto_send": "disabled",
            "duration_bucket": durationBucket,
            "trigger": trigger,
            "word_count_bucket": wordCountBucket,
        ]
        if let failureKind = telemetry.failureKind {
            properties["failure_kind"] = failureKind
        }
        return properties
    }
}

/// Why a take was saved without pasting: the 15-minute cap ended it, or the
/// user saved audio already captured (Transcribe captured audio after an
/// interruption, Retry saving). Only the cap gets the cap's words and events.
enum DictationSaveWithoutPasteReason: Equatable {
    case sessionCap
    case recoveredAudio

    init(stopTrigger: DictationTrigger) {
        self = stopTrigger == .sessionCap ? .sessionCap : .recoveredAudio
    }

    var diagnosticEvent: String {
        switch self {
        case .sessionCap: return "dictation_session_cap_saved"
        case .recoveredAudio: return "dictation_recovered_audio_saved"
        }
    }

    func runtimeOutcome(saveFailed: Bool) -> String {
        switch self {
        case .sessionCap: return saveFailed ? "session_cap_save_failed" : "session_cap_saved"
        case .recoveredAudio: return saveFailed ? "recovered_audio_save_failed" : "recovered_audio_saved"
        }
    }
}

/// How a take the 15-minute cap finalized without pasting is saved and shown.
enum DictationSessionCapSavePolicy {
    /// The cap saves to Markdown without pasting; history records it as such.
    static let delivery: DictationDelivery = .savedWithoutPaste

    enum Presentation: Equatable {
        /// Good news, not an error: the words are saved, with a way to paste them.
        case savedNotice(message: String, actionTitle: String)
        case error(String)
    }

    static func presentation(saveFailureMessage: String?, audioRetentionPending: Bool = false) -> Presentation {
        if let saveFailureMessage {
            return .error(saveFailureMessage)
        }
        // There's no paste-last shortcut any more; Dictations keeps the text.
        return .savedNotice(
            message: "Saved to Markdown. Paste it now, or find it later in Dictations."
                + (audioRetentionPending ? " \(DictationDeliveryPresentation.pendingAudioNotice)" : ""),
            actionTitle: "Paste"
        )
    }

    /// The line under the words in the island's not-pasted notice. Only a
    /// take the cap ended says it hit the limit.
    static func islandHint(audioRetentionPending: Bool, reason: DictationSaveWithoutPasteReason = .sessionCap) -> String {
        (reason == .sessionCap ? "Saved at the 15-minute limit. " : "Saved without pasting. ")
            + (audioRetentionPending ? DictationDeliveryPresentation.pendingAudioNotice : "It's also in Dictations.")
    }

    /// What the notice's Paste button shows after it tries to paste: the
    /// same as any take's paste, so a paste that didn't land keeps the words
    /// and Paste (or Copy) instead of a red error that drops them.
    static func pasteItResult(_ outcome: TextPasteOutcome) -> DictationDeliveryPresentation {
        DictationDeliveryPresentation.resolve(
            outcome: outcome, saveFailureMessage: nil, autoSend: .disabled, autoSendExpected: false
        )
    }
}
