import Foundation

/// Split the local mic into multiple speakers (off by default: one "You" track).
enum LocalSpeakerPreferences {

    private static let enabledKey = "local-speaker-split-enabled"

    /// Whether mic-channel diarization runs during meeting transcription.
    /// Default: false. Read by the pipeline runner on each meeting.
    static func isEnabled() -> Bool {
        UserDefaults.standard.bool(forKey: enabledKey)
    }

    static func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: enabledKey)
        NotificationCenter.default.post(name: .localSpeakerPrefsDidChange, object: nil)
    }
}

extension Notification.Name {
    static let localSpeakerPrefsDidChange = Notification.Name("localSpeakerPrefsDidChange")
}
