// Meeting/MissedCallNudgePreferences.swift
// Preference flag (default on) for the post-call "that call wasn't recorded" nudge.

import Foundation

enum MissedCallNudgePreferences {

    static let enabledKey = "missed-call-nudge-enabled"

    /// Whether the missed-call nudge may show. Defaults to true: until the user
    /// first opts out the key is absent, and absence means on.
    static func isEnabled(userDefaults: UserDefaults = .standard) -> Bool {
        guard userDefaults.object(forKey: enabledKey) != nil else { return true }
        return userDefaults.bool(forKey: enabledKey)
    }

    static func setEnabled(_ enabled: Bool, userDefaults: UserDefaults = .standard) {
        userDefaults.set(enabled, forKey: enabledKey)
    }
}
