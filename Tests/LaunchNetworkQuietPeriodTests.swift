import Foundation

func testLaunchNetworkQuietPeriod() {
    runSuite("LaunchNetworkQuietPeriod counts down from process start and never goes negative") {
        let start = Date(timeIntervalSince1970: 10_000)
        let end = LaunchNetworkQuietPeriod.endDate(processStartDate: start)
        assertEqual(end.timeIntervalSince(start), LaunchNetworkQuietPeriod.duration, "the quiet period starts at process start")
        assertTrue(LaunchNetworkQuietPeriod.duration >= 120, "the quiet period lasts minutes, not seconds")
        assertEqual(
            LaunchNetworkQuietPeriod.remaining(until: end, now: start.addingTimeInterval(60)),
            LaunchNetworkQuietPeriod.duration - 60,
            "a minute in, the rest of the period remains"
        )
        assertEqual(
            LaunchNetworkQuietPeriod.remaining(until: end, now: end.addingTimeInterval(5)),
            0,
            "after the period nothing remains"
        )
    }

    runSuite("LaunchNetworkQuietPeriod turns the kernel start time into a date and rejects unset values") {
        assertEqual(
            LaunchNetworkQuietPeriod.startDate(seconds: 1_700_000_000, microseconds: 250_000),
            Optional(Date(timeIntervalSince1970: 1_700_000_000.25)),
            "seconds and microseconds combine"
        )
        assertNil(LaunchNetworkQuietPeriod.startDate(seconds: 0, microseconds: 0), "an unset start time is rejected")
        assertNil(LaunchNetworkQuietPeriod.startDate(seconds: 1_700_000_000, microseconds: 1_000_000), "out-of-range microseconds are rejected")
    }

    runSuite("UpdaterLaunchStartPlan holds the automatic update check until the quiet period ends") {
        assertEqual(
            UpdaterLaunchStartPlan.plan(hasConfiguredFeed: true, automaticChecksEnabled: true, quietPeriodRemaining: 240),
            .startAndCheck(after: 240),
            "automatic checks wait out the quiet period"
        )
        assertEqual(
            UpdaterLaunchStartPlan.plan(hasConfiguredFeed: true, automaticChecksEnabled: true, quietPeriodRemaining: -3),
            .startAndCheck(after: 0),
            "a late start checks at once"
        )
    }

    runSuite("UpdaterLaunchStartPlan never reads the feed at launch when automatic checks are off") {
        assertEqual(
            UpdaterLaunchStartPlan.plan(hasConfiguredFeed: true, automaticChecksEnabled: false, quietPeriodRemaining: 240),
            .startNowWithoutChecking,
            "checks off starts Sparkle offline and doesn't read the feed"
        )
        assertEqual(
            UpdaterLaunchStartPlan.plan(hasConfiguredFeed: false, automaticChecksEnabled: true, quietPeriodRemaining: 240),
            .noFeed,
            "a build without a feed never starts Sparkle"
        )
    }
}
