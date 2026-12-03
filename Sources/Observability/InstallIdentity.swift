import Foundation

/// App-generated identity only. Never derived from hardware, account, email, or content.
enum InstallIdentity {
    static let storageKey = "observability-anonymous-analytics-id"
    static let firstLaunchKey = "observability-first-launch-day"
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var cachedStandardFirstLaunchDay: String?
        let utcDayFormatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyy-MM-dd"
            return formatter
        }()
    }

    private static let state = State()
    private static let cachedAppVersion: String =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
    private static let cachedBuildRevision: String = AnalyticsRuntimeConfiguration.buildRevision(
        environment: AnalyticsRuntimeConfiguration.processBuildMetadataEnvironment
    )
    private static let cachedOSMajor: String =
        "\(ProcessInfo.processInfo.operatingSystemVersion.majorVersion)"
    private static let cachedInstallChannel: String = AnalyticsRuntimeConfiguration.buildChannel(
        environment: AnalyticsRuntimeConfiguration.processBuildMetadataEnvironment
    )

    static func id(userDefaults: UserDefaults = .standard) -> String {
        state.lock.lock()
        defer { state.lock.unlock() }
        // Preserve the existing PostHog UUID byte-for-byte so upgrades do not split people.
        if let existing = userDefaults.string(forKey: storageKey), UUID(uuidString: existing) != nil {
            return existing
        }
        let id = UUID().uuidString
        userDefaults.set(id, forKey: storageKey)
        return id
    }

    static func firstLaunchDay(userDefaults: UserDefaults = .standard, now: Date = Date()) -> String {
        state.lock.lock()
        defer { state.lock.unlock() }
        let isStandard = userDefaults === UserDefaults.standard
        if isStandard, let cached = state.cachedStandardFirstLaunchDay {
            return cached
        }
        if let existing = userDefaults.string(forKey: firstLaunchKey),
           isValidDayString(existing) {
            if isStandard { state.cachedStandardFirstLaunchDay = existing }
            return existing
        }
        let day = state.utcDayFormatter.string(from: now)
        userDefaults.set(day, forKey: firstLaunchKey)
        if isStandard { state.cachedStandardFirstLaunchDay = day }
        return day
    }

    static func traits(userDefaults: UserDefaults = .standard, now: Date = Date()) -> [String: String] {
        let observedDay = firstLaunchDay(userDefaults: userDefaults, now: now)
        return [
            "analytics_opt_in": "true",
            "app_version": cachedAppVersion,
            "build_revision": cachedBuildRevision,
            "os_major": cachedOSMajor,
            "install_channel": cachedInstallChannel,
            // For upgrades this is the first observed day with this instrumentation.
            "first_launch_at": observedDay,
            "first_observed_at": observedDay,
            "observation_basis": "first_observed_not_install",
        ]
    }

    private static func isValidDayString(_ value: String) -> Bool {
        let utf8 = value.utf8
        guard utf8.count == 10 else { return false }
        var idx = utf8.startIndex
        for pos in 0..<10 {
            let byte = utf8[idx]
            if pos == 4 || pos == 7 {
                guard byte == 0x2D else { return false }
            } else {
                guard byte >= 0x30 && byte <= 0x39 else { return false }
            }
            idx = utf8.index(after: idx)
        }
        return true
    }
}
