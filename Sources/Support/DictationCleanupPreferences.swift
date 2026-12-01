import Foundation

enum DictationCleanupPreferences {
    static let enabledKey = "dictationCleanupEnabled"
    static let smartCleanupEnabledKey = "dictationSmartCleanupEnabled"

    static func isEnabled(userDefaults: UserDefaults = .standard) -> Bool {
        if userDefaults.object(forKey: enabledKey) == nil {
            return true
        }
        return userDefaults.bool(forKey: enabledKey)
    }

    static func setEnabled(_ enabled: Bool, userDefaults: UserDefaults = .standard) {
        userDefaults.set(enabled, forKey: enabledKey)
    }

    /// The on-device AI pass after the regex rules. Off until the user turns
    /// it on, and it only runs while "Clean up pasted text" is on too.
    static func isSmartCleanupEnabled(userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.bool(forKey: smartCleanupEnabledKey)
    }

    static func setSmartCleanupEnabled(_ enabled: Bool, userDefaults: UserDefaults = .standard) {
        userDefaults.set(enabled, forKey: smartCleanupEnabledKey)
    }

    /// True only when both switches are on.
    static func isSmartCleanupActive(userDefaults: UserDefaults = .standard) -> Bool {
        isEnabled(userDefaults: userDefaults) && isSmartCleanupEnabled(userDefaults: userDefaults)
    }
}
