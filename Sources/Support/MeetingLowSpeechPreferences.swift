import Foundation

/// Settings › Advanced › "Skip meetings with no real talk". Off by default, so
/// nobody loses a meeting by surprise. When on, a live meeting with less
/// detected speech than `minimumSeconds` isn't saved: no Markdown, no retained
/// audio. Core measures the speech (`LowSpeechSkipGate`); this only holds the
/// two stored choices and the island's wording.
enum MeetingLowSpeechPreferences {
    static let enabledKey = "meetingSkipLowSpeechEnabled"
    static let minimumSecondsKey = "meetingSkipLowSpeechMinimumSeconds"

    /// What Settings offers, shortest first.
    static let choices: [Int] = [15, 30, 60]
    static let defaultSeconds = 30

    static func isEnabled(userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.bool(forKey: enabledKey)
    }

    static func setEnabled(_ enabled: Bool, userDefaults: UserDefaults = .standard) {
        userDefaults.set(enabled, forKey: enabledKey)
    }

    /// The saved choice; anything that isn't one of `choices` reads as 30 s.
    static func minimumSeconds(userDefaults: UserDefaults = .standard) -> Int {
        let saved = userDefaults.integer(forKey: minimumSecondsKey)
        return choices.contains(saved) ? saved : defaultSeconds
    }

    static func setMinimumSeconds(_ seconds: Int, userDefaults: UserDefaults = .standard) {
        userDefaults.set(choices.contains(seconds) ? seconds : defaultSeconds, forKey: minimumSecondsKey)
    }

    /// What a live meeting passes to Core: nil while the switch is off.
    static func activeMinimumSeconds(userDefaults: UserDefaults = .standard) -> TimeInterval? {
        isEnabled(userDefaults: userDefaults) ? TimeInterval(minimumSeconds(userDefaults: userDefaults)) : nil
    }

    // MARK: - Words

    static let toggleTitle = "Skip meetings with no real talk"

    static func toggleSubtitle(seconds: Int) -> String {
        "Recordings with under \(seconds) seconds of speech aren't saved."
    }

    static let pickerTitle = "Speech needed to keep a meeting"

    static func choiceLabel(_ seconds: Int) -> String {
        "\(seconds) s"
    }

    /// The island's notice after a skip, in two parts: "Skipped" and "Under
    /// 30 s of talk". Read together: "Skipped — under 30 s of talk".
    static let skippedTitle = "Skipped"

    static func skippedDetail(seconds: Int) -> String {
        "Under \(seconds) s of talk"
    }

    static func skippedNotice(seconds: Int) -> String {
        "\(skippedTitle) — under \(seconds) s of talk"
    }
}
