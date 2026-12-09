import Foundation

/// The sidebar version line's own update check. It is on while a check the
/// person started from the footer is in flight, or while its "Up to date"
/// answer lingers for a few seconds; otherwise the line is the plain version.
struct SettingsFooterVersionCheck {
    private(set) var isActive = false
    /// Settles the line after "Up to date" has lingered. Only the newest one
    /// may settle it.
    private var lingerTask: Task<Void, Never>?

    /// The person clicked the version. An older linger must not cut this
    /// check short.
    mutating func start() {
        cancelLinger()
        isActive = true
    }

    /// Reacts to an updater status change. Returns true when "Up to date"
    /// should start lingering (the caller schedules `linger(_:)`).
    mutating func statusChanged(wasChecking: Bool, isChecking: Bool, isUpToDate: Bool) -> Bool {
        guard isActive else { return false }
        if isChecking {
            cancelLinger()
            return false
        }
        // Later changes while "Up to date" shows don't stretch the linger.
        if isUpToDate { return lingerTask == nil }
        // A check that ended any other way (offline, an update found) is over;
        // keeping the flag would echo later background probes in the footer.
        if wasChecking { settle() }
        return false
    }

    /// Keeps `task` as the one linger allowed to settle the line.
    mutating func linger(_ task: Task<Void, Never>) {
        cancelLinger()
        lingerTask = task
    }

    mutating func settle() {
        cancelLinger()
        isActive = false
    }

    private mutating func cancelLinger() {
        lingerTask?.cancel()
        lingerTask = nil
    }
}
