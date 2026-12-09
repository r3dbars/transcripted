import Foundation

/// Once-a-day analytics events that other modules build, such as
/// `speaker_library_snapshot`. They ride the reporter's tick (the one that
/// sends `app_active_day`) and use the same throttle: one per local day,
/// remembered as the day key under the task's own `UserDefaults` key, nothing
/// sent while analytics is off or the build has no API key (harness launches).
///
/// A task's `build` runs on `workQueue`, never on the main actor or the
/// reporter's delivery queue, so it may read a database. It returns `.send`,
/// `.nothingToday` (send nothing and use up the day) or `.notReady` (send
/// nothing and try again next tick; `runDue` reports it as unsettled so the
/// reporter keeps retrying on a capped backoff until it settles). Only the last sent day key is stored. Each task sends its own
/// event through `AnalyticsReporter.track` with a literal name, so the
/// analytics toggle applies and `check-analytics-emitters.py` sees it.
final class AnalyticsDailyTasks: @unchecked Sendable { // mutable state is guarded by `lock`
    enum Outcome: Sendable {
        case send([String: String])
        case nothingToday
        case notReady
    }

    struct DailyTask: Sendable {
        let storageKey: String
        let build: @Sendable () -> Outcome
        let send: @Sendable ([String: String]) -> Void
    }

    static let shared = AnalyticsDailyTasks(
        userDefaults: .standard,
        currentDate: { Date() },
        // Follows the user's time zone changes for the day boundary.
        calendar: .autoupdatingCurrent,
        workQueue: DispatchQueue(label: "com.transcripted.analytics.daily-tasks", qos: .utility),
        isAllowed: {
            let reporter = AnalyticsReporter.shared
            return reporter.apiKey != nil && reporter.captureHost != nil && reporter.analyticsEnabled()
        }
    )

    private let userDefaults: UserDefaults
    private let currentDate: @Sendable () -> Date
    private let calendar: Calendar
    private let workQueue: DispatchQueue
    private let isAllowed: @Sendable () -> Bool
    private let lock = NSLock()
    private var tasks: [DailyTask] = []
    private var inFlight: Set<String> = []

    init(
        userDefaults: UserDefaults,
        currentDate: @escaping @Sendable () -> Date,
        calendar: Calendar = .current,
        workQueue: DispatchQueue,
        isAllowed: @escaping @Sendable () -> Bool
    ) {
        self.userDefaults = userDefaults
        self.currentDate = currentDate
        self.calendar = calendar
        self.workQueue = workQueue
        self.isAllowed = isAllowed
    }

    /// Adds a task, replacing one registered under the same storage key.
    func register(_ task: DailyTask) {
        lock.lock()
        tasks.removeAll { $0.storageKey == task.storageKey }
        tasks.append(task)
        lock.unlock()
    }

    /// Starts every task whose day hasn't been sent yet. Returns whether any
    /// task is still unsettled for today (just started, still building, or
    /// last answered `.notReady`), so the caller knows to tick again.
    @discardableResult
    func runDue() -> Bool {
        guard isAllowed() else { return false }
        let today = UsageHealthStore.dayKey(currentDate(), calendar: calendar)
        lock.lock()
        let unsettled = tasks.filter { userDefaults.string(forKey: $0.storageKey) != today }
        let due = unsettled.filter { !inFlight.contains($0.storageKey) }
        due.forEach { inFlight.insert($0.storageKey) }
        lock.unlock()

        for task in due {
            workQueue.async { [self] in
                let outcome = task.build()
                lock.lock()
                inFlight.remove(task.storageKey)
                var properties: [String: String]?
                let usesDay: Bool
                switch outcome {
                case .send(let built): properties = built; usesDay = true
                case .nothingToday: usesDay = true
                case .notReady: usesDay = false
                }
                let fresh = usesDay && isAllowed() && userDefaults.string(forKey: task.storageKey) != today
                if fresh { userDefaults.set(today, forKey: task.storageKey) } else { properties = nil }
                lock.unlock()
                if let properties { task.send(properties) }
            }
        }
        return !unsettled.isEmpty
    }
}
