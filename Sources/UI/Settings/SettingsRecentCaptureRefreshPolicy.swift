import Foundation

enum SettingsRecentCaptureRefreshPolicy {
    /// Today loads its own snapshot (`TodayViewModel`), and Writing doesn't
    /// list meetings or dictations.
    static func loadsHomeDashboard(_ page: TranscriptedSettingsPage) -> Bool {
        page == .home || page == .dictations
    }

    static func shouldStartDashboardRefresh(
        for page: TranscriptedSettingsPage,
        force: Bool,
        isInFlight: Bool,
        lastStartedAt: Date?,
        now: Date
    ) -> Bool {
        guard loadsHomeDashboard(page) else {
            return false
        }

        return SettingsDashboardRefreshPolicy.shouldStartRefresh(
            force: force,
            isInFlight: isInFlight,
            lastStartedAt: lastStartedAt,
            now: now
        )
    }
}

enum SettingsDashboardRefreshPolicy {
    static let passiveRefreshMinimumInterval: TimeInterval = 1.5

    static func shouldStartRefresh(
        force: Bool,
        isInFlight: Bool,
        lastStartedAt: Date?,
        now: Date
    ) -> Bool {
        if force {
            return true
        }

        if isInFlight {
            return false
        }

        guard let lastStartedAt else {
            return true
        }

        return now.timeIntervalSince(lastStartedAt) >= passiveRefreshMinimumInterval
    }
}
