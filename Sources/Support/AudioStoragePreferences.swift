import Foundation

enum AudioRetentionWindow: String, CaseIterable, Identifiable {
    /// Delete a meeting's audio once its transcript is saved and its speakers
    /// are named, and never keep it past `dontKeepFallbackDays` either way.
    case dontKeep = "dont_keep"
    case sevenDays = "7_days"
    case thirtyDays = "30_days"
    case never

    /// The longest "Don't keep" holds audio for a meeting whose speakers are
    /// never named: the shortest timed window, so audio can't pile up.
    static let dontKeepFallbackDays = 7

    var id: String { rawValue }

    /// The age past which audio goes whatever else is true. "Don't keep"
    /// also deletes earlier, once a meeting is done (`deletesOnceDone`).
    var days: Int? {
        switch self {
        case .dontKeep:
            return Self.dontKeepFallbackDays
        case .sevenDays:
            return 7
        case .thirtyDays:
            return 30
        case .never:
            return nil
        }
    }

    /// Before the failed-recording warning existed, both short choices gave
    /// untranscribed audio 30 days. An upgrade alone must never shorten that.
    func failedMeetingDays(confirmedWindow: String?) -> Int? {
        guard let days else { return nil }
        return confirmedWindow == rawValue ? days : max(30, days)
    }

    /// True for "Don't keep": audio goes as soon as the meeting's transcript
    /// is saved and its speakers are named, not on a timer.
    var deletesOnceDone: Bool { self == .dontKeep }

    var title: String {
        switch self {
        case .dontKeep:
            return "Don't keep"
        case .sevenDays:
            return "7 days"
        case .thirtyDays:
            return "30 days"
        case .never:
            return "Never"
        }
    }
}

enum AudioStoragePreferences {
    static let deleteAudioAfterKey = "meeting-audio-delete-after"

    static func deleteAudioAfter(userDefaults: UserDefaults = .standard) -> AudioRetentionWindow {
        guard let rawValue = userDefaults.string(forKey: deleteAudioAfterKey),
              let window = AudioRetentionWindow(rawValue: rawValue) else {
            return .never
        }
        return window
    }

    static let confirmedFailedWindowKey = "meeting-failed-audio-confirmed-window"

    /// Forever skips cleanup entirely, including entries on offline libraries.
    static func pruneFailedMeetings(userDefaults: UserDefaults = .standard, _ cleanup: (Int) -> Void) {
        let window = deleteAudioAfter(userDefaults: userDefaults)
        if let days = window.failedMeetingDays(confirmedWindow: userDefaults.string(forKey: confirmedFailedWindowKey)) {
            cleanup(days)
        }
    }

    /// Confirm the existing short window for failed recordings only. A
    /// stale prompt cannot change the current meeting retention choice.
    static func confirmFailedWindow(_ window: AudioRetentionWindow, userDefaults: UserDefaults = .standard) {
        guard window == deleteAudioAfter(userDefaults: userDefaults),
              window.days == 7,
              userDefaults.string(forKey: confirmedFailedWindowKey) != window.rawValue else { return }
        userDefaults.set(window.rawValue, forKey: confirmedFailedWindowKey)
    }

    /// The Storage picker confirms every finite window before applying it.
    static func setDeleteAudioAfter(
        _ window: AudioRetentionWindow,
        userDefaults: UserDefaults = .standard
    ) {
        if userDefaults.string(forKey: deleteAudioAfterKey) != window.rawValue {
            userDefaults.set(window.rawValue, forKey: deleteAudioAfterKey)
        }
        if window.days == 7 {
            confirmFailedWindow(window, userDefaults: userDefaults)
        } else if userDefaults.object(forKey: confirmedFailedWindowKey) != nil {
            userDefaults.removeObject(forKey: confirmedFailedWindowKey)
        }
    }
}

/// How long a dictation's audio is kept after its transcript saves. Separate
/// from the meeting window: dictation audio defaults to 30 days so a take can
/// be played back or transcribed again, and the text is always kept.
enum DictationAudioKeepWindow: String, CaseIterable, Identifiable {
    case off
    case sevenDays = "7_days"
    case thirtyDays = "30_days"
    case forever

    static let defaultWindow: DictationAudioKeepWindow = .thirtyDays

    var id: String { rawValue }

    /// Days a kept file lives; nil for `forever`, 0 for `off` (keep nothing).
    var days: Int? {
        switch self {
        case .off: return 0
        case .sevenDays: return 7
        case .thirtyDays: return 30
        case .forever: return nil
        }
    }

    var keepsAudio: Bool { self != .off }

    var title: String {
        switch self {
        case .off: return "Don't keep"
        case .sevenDays: return "7 days"
        case .thirtyDays: return "30 days"
        case .forever: return "Forever"
        }
    }

    /// True when switching from `self` to `other` can delete audio that is
    /// already kept, so the change should be confirmed first.
    func deletesKeptAudio(switchingTo other: DictationAudioKeepWindow) -> Bool {
        guard let newDays = other.days else { return false }
        guard let currentDays = days else { return true }
        return newDays < currentDays
    }
}

extension AudioStoragePreferences {
    static let dictationAudioKeepKey = "dictation-audio-keep"

    static func dictationAudioKeepWindow(userDefaults: UserDefaults = .standard) -> DictationAudioKeepWindow {
        guard let rawValue = userDefaults.string(forKey: dictationAudioKeepKey),
              let window = DictationAudioKeepWindow(rawValue: rawValue) else {
            return .defaultWindow
        }
        return window
    }

    static func setDictationAudioKeepWindow(
        _ window: DictationAudioKeepWindow,
        userDefaults: UserDefaults = .standard
    ) {
        userDefaults.set(window.rawValue, forKey: dictationAudioKeepKey)
    }
}
