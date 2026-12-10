import Foundation

/// Tracks whether the user has finished writing capture setup.
/// Foundation-only for fast tests.
enum WritingSetupState {
    static let completedKey = "WritingSetupCompleted"

    static func isCompleted(defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: completedKey)
    }

    static func markCompleted(defaults: UserDefaults) {
        defaults.set(true, forKey: completedKey)
    }
}
