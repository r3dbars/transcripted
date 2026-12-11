import Darwin
import Foundation

/// The first minutes after launch stay off the network for anything that can
/// wait. Anonymous analytics sends and the automatic update check (Sparkle's
/// scheduler and the launch-time check) hold until this period ends, so a
/// firewall sees a quiet launch. An overdue update check is the exception
/// (`UpdaterLaunchStartPlan`). Events tracked meanwhile are buffered, not
/// dropped. Crash reports are not held, and a user-initiated update check
/// runs at once. The host list is in `docs/threat-model.md`.
enum LaunchNetworkQuietPeriod {
    static let duration: TimeInterval = 300

    /// When this process started, from the kernel, so it doesn't depend on
    /// which object asks first.
    static let processStartDate: Date = kernelProcessStartDate ?? Date()

    /// The kernel's record of this process's start; nil if it can't be read.
    static let kernelProcessStartDate: Date? = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return startDate(seconds: Int(start.tv_sec), microseconds: Int(start.tv_usec))
    }()

    /// The kernel's start time as a date; nil for an unset (zero) or bad value.
    static func startDate(seconds: Int, microseconds: Int) -> Date? {
        guard seconds > 0, (0..<1_000_000).contains(microseconds) else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(seconds) + TimeInterval(microseconds) / 1_000_000)
    }

    static func endDate(processStartDate: Date = Self.processStartDate) -> Date {
        processStartDate.addingTimeInterval(duration)
    }

    /// Seconds left in the quiet period, never negative.
    static func remaining(until end: Date = endDate(), now: Date = Date()) -> TimeInterval {
        max(0, end.timeIntervalSince(now))
    }
}

/// What Sparkle does at launch. Starting Sparkle with automatic checks on
/// reads the feed right away when the last check is old, so that start waits.
/// Updates win over a quiet launch: when the last automatic check is overdue
/// (older than Sparkle's check interval, or never), the check runs
/// `overdueCheckDelay` after launch, so someone who only opens the app for a
/// few minutes at a time still gets updates. Otherwise it waits out the whole
/// quiet period. With checks off, starting is offline and nothing reads the
/// feed until the person asks.
enum UpdaterLaunchStartPlan: Equatable {
    case noFeed
    case startNowWithoutChecking
    case startAndCheck(after: TimeInterval)

    /// Long enough to stay out of the launch burst, short enough that any
    /// real session reaches it.
    static let overdueCheckDelay: TimeInterval = 30

    /// `lastCheckAge` is seconds since Sparkle's persisted last check (nil
    /// when it never checked). A negative age (clock moved back) counts as
    /// overdue, so a bad clock can't hold updates off.
    static func isOverdue(lastCheckAge: TimeInterval?, checkInterval: TimeInterval) -> Bool {
        guard let lastCheckAge else { return true }
        return lastCheckAge < 0 || lastCheckAge >= checkInterval
    }

    static func plan(
        hasConfiguredFeed: Bool,
        automaticChecksEnabled: Bool,
        secondsSinceLaunch: TimeInterval,
        lastCheckAge: TimeInterval?,
        checkInterval: TimeInterval
    ) -> UpdaterLaunchStartPlan {
        guard hasConfiguredFeed else { return .noFeed }
        guard automaticChecksEnabled else { return .startNowWithoutChecking }
        let target = isOverdue(lastCheckAge: lastCheckAge, checkInterval: checkInterval)
            ? overdueCheckDelay
            : LaunchNetworkQuietPeriod.duration
        return .startAndCheck(after: max(0, target - max(0, secondsSinceLaunch)))
    }
}
