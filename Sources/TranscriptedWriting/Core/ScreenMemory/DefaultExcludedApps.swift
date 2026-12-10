import Foundation

/// Password managers and Keychain Access, always excluded from Screen Memory
/// and Personal History. The user's exclusion list is additive, never a
/// replacement. Matching is exact (no prefixes) and case-insensitive.
public enum DefaultExcludedApps {
    public static let bundleIdentifiers: Set<String> = [
        // Apple
        "com.apple.keychainaccess",
        "com.apple.Passwords",
        // 1Password
        "com.1password.1password",
        "com.1password.1password7",
        "com.agilebits.onepassword7",
        "com.agilebits.onepassword-osx",
        // Bitwarden
        "com.bitwarden.desktop",
        // Dashlane
        "com.dashlane.dashlanephonefinal",
        // LastPass
        "com.lastpass.LastPass",
        // KeePass family
        "org.keepassxc.KeePassXC",
        "com.KeePass.mac",
        "com.hicknhacksoftware.MacPass",
        // Proton Pass
        "me.proton.pass.electron",
        // NordPass
        "com.nordsec.nordpass",
        // Enpass
        "in.sinew.Enpass-Desktop",
    ]

    private static let lowercasedBundleIdentifiers: Set<String> = Set(
        bundleIdentifiers.map { $0.lowercased() }
    )

    public static func isAlwaysExcluded(_ bundleIdentifier: String) -> Bool {
        lowercasedBundleIdentifiers.contains(bundleIdentifier.lowercased())
    }

    public static func union(with excludedApps: Set<String>) -> Set<String> {
        excludedApps.union(bundleIdentifiers)
    }

    public static func isExcluded(_ bundleIdentifier: String, configuredExcludedApps: Set<String>) -> Bool {
        let normalized = bundleIdentifier.lowercased()
        if lowercasedBundleIdentifiers.contains(normalized) { return true }
        guard !configuredExcludedApps.isEmpty else { return false }
        return configuredExcludedApps.contains { $0.lowercased() == normalized }
    }

    /// Same check, for a caller that keeps a pre-lowercased set.
    public static func isExcluded(_ bundleIdentifier: String, lowercasedExcludedApps: Set<String>) -> Bool {
        let normalized = bundleIdentifier.lowercased()
        return lowercasedBundleIdentifiers.contains(normalized)
            || lowercasedExcludedApps.contains(normalized)
    }
}
