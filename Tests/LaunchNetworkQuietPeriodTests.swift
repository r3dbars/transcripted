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

    let interval: TimeInterval = 4 * 3600
    func plan(
        feed: Bool = true,
        checks: Bool = true,
        sinceLaunch: TimeInterval = 0,
        lastCheckAge: TimeInterval?
    ) -> UpdaterLaunchStartPlan {
        UpdaterLaunchStartPlan.plan(
            hasConfiguredFeed: feed,
            automaticChecksEnabled: checks,
            secondsSinceLaunch: sinceLaunch,
            lastCheckAge: lastCheckAge,
            checkInterval: interval
        )
    }

    runSuite("UpdaterLaunchStartPlan holds a check that isn't due until the quiet period ends") {
        assertEqual(plan(lastCheckAge: 3600), .startAndCheck(after: LaunchNetworkQuietPeriod.duration), "a recent check waits out the quiet period")
        assertEqual(plan(sinceLaunch: 60, lastCheckAge: 3600), .startAndCheck(after: LaunchNetworkQuietPeriod.duration - 60), "time already spent counts")
        assertEqual(plan(sinceLaunch: 900, lastCheckAge: 3600), .startAndCheck(after: 0), "a late start checks at once")
    }

    runSuite("UpdaterLaunchStartPlan checks soon after launch when the last check is overdue") {
        let soon = UpdaterLaunchStartPlan.overdueCheckDelay
        assertTrue(soon < 60, "an overdue check runs within the first minute")
        assertEqual(plan(lastCheckAge: interval), .startAndCheck(after: soon), "a check exactly one interval old is due")
        assertEqual(plan(lastCheckAge: 30 * 86_400), .startAndCheck(after: soon), "a weeks-old check runs soon")
        assertEqual(plan(lastCheckAge: nil), .startAndCheck(after: soon), "a Mac that never checked runs soon")
        assertEqual(plan(lastCheckAge: -600), .startAndCheck(after: soon), "a clock moved back can't hold updates off")
    }

    runSuite("UpdaterLaunchStartPlan keeps updates coming for someone who only opens the app for 3 minutes") {
        // 3-minute sessions at uneven gaps: some start overdue, some don't,
        // and none lasts long enough to reach the 5-minute hold.
        let session: TimeInterval = 180
        let gaps: [TimeInterval] = [3_600, 7_200, 3_600, 14_400, 1_800, 3_600, 21_600, 7_200, 3_600, 3_600, 86_400, 3_600, 7_200, 10_800]
        var now: TimeInterval = 0
        var lastCheck: TimeInterval? = nil
        var overdueSessions = 0
        var overdueSessionsThatChecked = 0
        var notOverdueSessions = 0
        for gap in gaps + gaps + gaps {
            let age = lastCheck.map { now - $0 }
            let overdue = UpdaterLaunchStartPlan.isOverdue(lastCheckAge: age, checkInterval: interval)
            if overdue { overdueSessions += 1 } else { notOverdueSessions += 1 }
            if case .startAndCheck(let after) = plan(lastCheckAge: age), after < session {
                lastCheck = now + after
                if overdue { overdueSessionsThatChecked += 1 }
            }
            now += gap
        }
        assertTrue(notOverdueSessions > 0 && overdueSessions > 0, "the schedule mixes both cases")
        assertEqual(overdueSessionsThatChecked, overdueSessions, "every short session that starts overdue checks before it ends")
    }

    runSuite("UpdaterLaunchStartPlan never reads the feed at launch when automatic checks are off") {
        assertEqual(plan(checks: false, lastCheckAge: nil), .startNowWithoutChecking, "checks off starts Sparkle offline, overdue or not")
        assertEqual(plan(feed: false, lastCheckAge: nil), .noFeed, "a build without a feed never starts Sparkle")
    }
}
