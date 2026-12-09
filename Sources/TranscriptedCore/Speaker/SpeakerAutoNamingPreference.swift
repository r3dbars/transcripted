import Foundation

/// The standard silent-naming cutoff shared by the app and its CLI.
public enum SpeakerAutoNamingPreference {
    // Keep the floor above the shipped within-meeting consolidation bars.
    public static let allowedRange = 0.91...1.0
    public static let preferenceKey = "speaker-match-threshold"

    public static func cutoff(in domain: String) -> Double? {
        guard CFPreferencesAppSynchronize(domain as CFString) else { return nil }
        return storedCutoff(in: domain)
    }

    /// Passing nil restores the active voiceprint model's calibrated cutoff.
    public static func save(_ cutoff: Double?, in domain: String) -> Bool {
        if let cutoff, !allowedRange.contains(cutoff) { return false }
        CFPreferencesSetAppValue(preferenceKey as CFString, cutoff.map { NSNumber(value: $0) }, domain as CFString)
        return CFPreferencesAppSynchronize(domain as CFString) && storedCutoff(in: domain) == cutoff
    }

    private static func storedCutoff(in domain: String) -> Double? {
        guard let value = CFPreferencesCopyAppValue(preferenceKey as CFString, domain as CFString),
              CFGetTypeID(value) == CFNumberGetTypeID(),
              let cutoff = value as? Double, allowedRange.contains(cutoff) else { return nil }
        return cutoff
    }
}
