// Support/AutoRecordDetectedCallsPreferences.swift
// Opt-in auto-start for proven detected calls. Nested under Auto-detect
// calls; off until the user turns it on. See MeetingAutoRecordPolicy.

import Foundation

enum AutoRecordDetectedCallsPreferences {

    static let enabledKey = "auto-record-detected-calls-enabled"
    static let consentAcknowledgedKey = "auto-record-detected-calls-consent-acknowledged"

    /// Stored toggle, ignoring whether auto-detect is on. Absent means off.
    static func isStoredOn(userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.bool(forKey: enabledKey)
    }

    /// Whether auto-start may fire. Requires Auto-detect calls as well.
    static func isEnabled(userDefaults: UserDefaults = .standard) -> Bool {
        AutoCallDetectionPreferences.isEnabled(userDefaults: userDefaults)
            && isStoredOn(userDefaults: userDefaults)
    }

    /// Call apps auto-record can start for, by their detector id. Stored
    /// as the apps the person turned off, so an app added later starts
    /// selected only once the master switch is already a deliberate choice.
    static let disabledAppsKey = "auto-record-detected-calls-disabled-apps"

    struct App: Equatable {
        let id: String
        let title: String
    }

    /// The apps auto-start has proof rules for (`MeetingAutoRecordPolicy`).
    /// The ids match `MeetingPromptProvider` raw values.
    static let apps: [App] = [
        App(id: "zoom", title: "Zoom"),
        App(id: "teams", title: "Microsoft Teams"),
        App(id: "googleMeet", title: "Google Meet"),
    ]

    /// Whether this app is selected. Every supported app is selected until
    /// the person turns it off; an unsupported id never is.
    static func isAppSelected(_ appID: String, userDefaults: UserDefaults = .standard) -> Bool {
        guard apps.contains(where: { $0.id == appID }) else { return false }
        let disabled = userDefaults.stringArray(forKey: disabledAppsKey) ?? []
        return !disabled.contains(appID)
    }

    static func setAppSelected(_ appID: String, _ selected: Bool, userDefaults: UserDefaults = .standard) {
        var disabled = Set(userDefaults.stringArray(forKey: disabledAppsKey) ?? [])
        if selected { disabled.remove(appID) } else { disabled.insert(appID) }
        userDefaults.set(disabled.sorted(), forKey: disabledAppsKey)
        NotificationCenter.default.post(name: .autoRecordDetectedCallsPrefsDidChange, object: nil)
    }

    /// Whether a detected call in this app may auto-start: Auto-detect
    /// calls, the master switch, and this app all on.
    static func isEnabled(forApp appID: String, userDefaults: UserDefaults = .standard) -> Bool {
        isEnabled(userDefaults: userDefaults) && isAppSelected(appID, userDefaults: userDefaults)
    }

    static func setEnabled(_ enabled: Bool, userDefaults: UserDefaults = .standard) {
        userDefaults.set(enabled, forKey: enabledKey)
        NotificationCenter.default.post(name: .autoRecordDetectedCallsPrefsDidChange, object: nil)
    }

    static func hasAcknowledgedConsent(userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.bool(forKey: consentAcknowledgedKey)
    }

    static func acknowledgeConsent(userDefaults: UserDefaults = .standard) {
        userDefaults.set(true, forKey: consentAcknowledgedKey)
    }
}

/// Copy and the one-time enable confirmation for auto-record.
enum AutoRecordDetectedCallsConsentPolicy {
    static let title = "Record other people without asking?"
    static let message = "When Transcripted is sure you're in a Zoom, Teams, or Meet call, it will start recording on its own. The other people on the call are not asked. Check that recording is allowed where you are, and tell people when you record."
    static let confirmTitle = "Record automatically"

    static func shouldConfirm(acknowledged: Bool) -> Bool {
        !acknowledged
    }
}

extension Notification.Name {
    static let autoRecordDetectedCallsPrefsDidChange = Notification.Name("autoRecordDetectedCallsPrefsDidChange")
}
