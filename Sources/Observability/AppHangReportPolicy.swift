import Foundation

/// Decides which Sentry app-hang reports are real freezes: only 5+ second
/// freezes, and none while a modal popup was showing (its run loop stalls the watchdog).
enum AppHangReportPolicy {
    /// A freeze must last this long before it is reported (Sentry's default is 2 s).
    static let timeoutSeconds: TimeInterval = 5

    /// A popup that closed this recently can still explain a hang: the
    /// watchdog's ping may have waited behind it and landed just after.
    static let popupGraceSeconds: TimeInterval = 1

    static func isAppHang(mechanismType: String?) -> Bool {
        mechanismType == "AppHang"
    }
}

/// Thread-safe record of whether a popup is on screen. AppKit notifications
/// update it on the main thread; Sentry reads it from its watchdog thread
/// while the main thread may be stuck, so it never touches AppKit itself.
final class PopupPresenceTracker: @unchecked Sendable {
    static let shared = PopupPresenceTracker()

    private let lock = NSLock()
    private var openPopups: Set<ObjectIdentifier> = []
    private var lastClosedAt: Date?

    func popupOpened(_ id: ObjectIdentifier) {
        lock.lock()
        defer { lock.unlock() }
        openPopups.insert(id)
    }

    func popupClosed(_ id: ObjectIdentifier, now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        guard openPopups.remove(id) != nil else { return }
        lastClosedAt = now
    }

    func isPopupLikely(now: Date = Date(), grace: TimeInterval = AppHangReportPolicy.popupGraceSeconds) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if !openPopups.isEmpty { return true }
        guard let lastClosedAt else { return false }
        return now.timeIntervalSince(lastClosedAt) < grace
    }
}
