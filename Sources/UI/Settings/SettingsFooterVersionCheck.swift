import Foundation

/// The sidebar version line's own update check. It is on while a check the
/// person started from the footer is in flight, while it shows an update that
/// check found, or while its "Up to date" answer lingers for a few seconds;
/// otherwise the line is the plain version.
struct SettingsFooterVersionCheck {
    /// Where the updater is, as far as the footer cares.
    enum UpdaterStep: Equatable {
        /// Nothing in flight and nothing found (ready to check, or not yet known).
        case idle
        case checking
        case upToDate
        /// An update is available, downloading or ready to install.
        case update
    }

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
    mutating func statusChanged(from old: UpdaterStep, to new: UpdaterStep) -> Bool {
        guard isActive else { return false }
        switch new {
        case .checking:
            cancelLinger()
            return false
        case .upToDate:
            // Later changes while "Up to date" shows don't stretch the linger.
            return lingerTask == nil
        case .update:
            // A found update answers in place ("Downloading update") until
            // the updater moves on.
            return false
        case .idle:
            // The check ended without an answer (offline, failed), or the
            // update it found went away. Keeping the flag would echo later
            // background probes in the footer.
            if old != .idle { settle() }
            return false
        }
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
