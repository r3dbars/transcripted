#if canImport(TranscriptedWritingCore)
import TranscriptedWritingCore
#endif
import Foundation

/// Settings shared between Transcripted and its capture keyboard process.
struct TildeSettings {
    static let keyboardSuiteName = PersonalHistorySettingsContract.keyboardSuiteName

    private let keyboard: UserDefaults

    init(keyboard: UserDefaults? = UserDefaults(suiteName: TildeSettings.keyboardSuiteName)) {
        self.keyboard = keyboard ?? .standard
    }

    var personalHistoryEnabled: Bool {
        get { keyboard.bool(forKey: PersonalHistorySettingsContract.enabledKey) }
        nonmutating set { keyboard.set(newValue, forKey: PersonalHistorySettingsContract.enabledKey) }
    }

    var personalHistoryExcludedApps: Set<String> {
        get {
            Set(PersonalHistoryCapturePolicy.normalizedExcludedApps(
                keyboard.stringArray(forKey: PersonalHistorySettingsContract.excludedAppsKey) ?? []
            ))
        }
        nonmutating set {
            keyboard.set(
                PersonalHistoryCapturePolicy.normalizedExcludedApps(newValue),
                forKey: PersonalHistorySettingsContract.excludedAppsKey
            )
        }
    }

    var personalHistoryIdentifier: String? {
        get {
            guard let value = keyboard.string(forKey: PersonalHistorySettingsContract.historyIdentifierKey),
                  PersonalHistoryEvent.validIdentifier(value) else { return nil }
            return value
        }
        nonmutating set {
            keyboard.set(newValue, forKey: PersonalHistorySettingsContract.historyIdentifierKey)
        }
    }

    var personalHistoryConsentIdentifier: String? {
        get {
            guard let value = keyboard.string(
                forKey: PersonalHistorySettingsContract.consentIdentifierKey
            ), PersonalHistoryEvent.validIdentifier(value) else { return nil }
            return value
        }
        nonmutating set {
            keyboard.set(newValue, forKey: PersonalHistorySettingsContract.consentIdentifierKey)
        }
    }

    var pausedUntil: Date? {
        let stamp = keyboard.double(forKey: PersonalHistorySettingsContract.pausedUntilKey)
        guard stamp > 0 else { return nil }
        let date = Date(timeIntervalSince1970: stamp)
        return date > Date() ? date : nil
    }

    func pause(for interval: TimeInterval, now: Date = Date()) {
        keyboard.set(
            now.addingTimeInterval(interval).timeIntervalSince1970,
            forKey: PersonalHistorySettingsContract.pausedUntilKey
        )
    }

    func resume() {
        keyboard.set(0, forKey: PersonalHistorySettingsContract.pausedUntilKey)
    }
}
