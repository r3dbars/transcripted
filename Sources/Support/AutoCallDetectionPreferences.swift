// Support/AutoCallDetectionPreferences.swift
// Preference flag for Auto-detect calls: every offer to record a meeting.
//
// When enabled, MicActivityMonitor watches which process holds the microphone
// input and the meeting-prompt detector offers to record when a call starts —
// including a spontaneous Google Meet with no calendar invite — when a calendar
// meeting with a call link is about to start, or when Webex or FaceTime is open.
//
// When off, none of those reminders show. Calendar titles and split offers
// during a recording don't depend on it.
//
// Default ON (product decision 2026-06-14). Everything
// stays on-device — we read which app holds the mic (metadata), never audio —
// but it is still surfaced behind a clear Settings toggle so it can be turned off.

import Foundation

enum AutoCallDetectionPreferences {

    static let enabledKey = "auto-call-detection-enabled"

    private static let standardCache = PreferenceCache(
        userDefaults: .standard,
        notificationCenter: .default
    )

    /// In-memory cache for `UserDefaults.standard` so hot-path checks (such as
    /// `MicActivityMonitor.scanAndEmit` on the main actor every 5 s) never block
    /// on a stalled `cfprefsd` XPC read. Direct writes through `setEnabled`
    /// update the cached value synchronously; other in-process `UserDefaults`
    /// writes refresh off-main via `UserDefaults.didChangeNotification` (macOS
    /// only posts that notification for in-process changes, not cross-process
    /// writes).
    final class PreferenceCache: @unchecked Sendable {
        private let lock = NSLock()
        private let userDefaults: UserDefaults
        private let notificationCenter: NotificationCenter
        private let refreshQueue: DispatchQueue
        private var cachedValue: Bool?
        private var generation: UInt64 = 0
        private var directWriteDepth = 0
        private var observerTokens: [NSObjectProtocol] = []

        init(
            userDefaults: UserDefaults,
            notificationCenter: NotificationCenter = .default
        ) {
            self.userDefaults = userDefaults
            self.notificationCenter = notificationCenter
            self.refreshQueue = DispatchQueue(
                label: "com.transcripted.auto-call-detection-prefs-cache",
                qos: .utility
            )

            observerTokens.append(notificationCenter.addObserver(
                forName: UserDefaults.didChangeNotification,
                object: userDefaults,
                queue: nil
            ) { [weak self] _ in
                self?.scheduleBackgroundRefresh()
            })
            observerTokens.append(notificationCenter.addObserver(
                forName: .autoCallDetectionPrefsDidChange,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.refreshImmediatelyIfExternal()
            })
        }

        deinit {
            for token in observerTokens {
                notificationCenter.removeObserver(token)
            }
        }

        func isEnabled() -> Bool {
            let startGeneration: UInt64
            lock.lock()
            if let cached = cachedValue {
                lock.unlock()
                return cached
            }
            startGeneration = generation
            lock.unlock()

            let fresh = readFromBackingStore()
            lock.lock()
            if generation == startGeneration && cachedValue == nil {
                cachedValue = fresh
            }
            let result = cachedValue ?? fresh
            lock.unlock()
            return result
        }

        func updateForDirectWrite(_ enabled: Bool, perform: () -> Void) {
            lock.lock()
            generation &+= 1
            cachedValue = enabled
            directWriteDepth += 1
            lock.unlock()

            defer {
                lock.lock()
                directWriteDepth -= 1
                lock.unlock()
            }
            perform()
        }

        private func scheduleBackgroundRefresh() {
            let scheduledGeneration: UInt64
            lock.lock()
            if directWriteDepth > 0 {
                lock.unlock()
                return
            }
            scheduledGeneration = generation
            lock.unlock()

            refreshQueue.async { [weak self] in
                guard let self else { return }
                let fresh = self.readFromBackingStore()
                self.lock.lock()
                if self.generation == scheduledGeneration {
                    self.cachedValue = fresh
                }
                self.lock.unlock()
            }
        }

        private func refreshImmediatelyIfExternal() {
            let startGeneration: UInt64
            lock.lock()
            if directWriteDepth > 0 {
                lock.unlock()
                return
            }
            startGeneration = generation
            lock.unlock()

            let fresh = readFromBackingStore()
            lock.lock()
            if generation == startGeneration {
                generation &+= 1
                cachedValue = fresh
            }
            lock.unlock()
        }

        private func readFromBackingStore() -> Bool {
            AutoCallDetectionPreferences.readUncached(from: userDefaults)
        }
    }

    /// Whether calls are detected and reminders to record show. Defaults to
    /// true: until the user first toggles it the key is absent, and absence
    /// means on.
    static func isEnabled(userDefaults: UserDefaults = .standard) -> Bool {
        if userDefaults === UserDefaults.standard {
            return standardCache.isEnabled()
        }
        return readUncached(from: userDefaults)
    }

    static func setEnabled(_ enabled: Bool, userDefaults: UserDefaults = .standard) {
        if userDefaults === UserDefaults.standard {
            standardCache.updateForDirectWrite(enabled) {
                persistAndNotify(enabled, userDefaults: userDefaults)
            }
            return
        }
        persistAndNotify(enabled, userDefaults: userDefaults)
    }

    static func readUncached(from userDefaults: UserDefaults) -> Bool {
        guard userDefaults.object(forKey: enabledKey) != nil else { return true }
        return userDefaults.bool(forKey: enabledKey)
    }

    private static func persistAndNotify(_ enabled: Bool, userDefaults: UserDefaults) {
        userDefaults.set(enabled, forKey: enabledKey)
        if !enabled {
            // Turning Auto-detect off must not quietly re-enable auto-record
            // the next time Auto-detect comes back on.
            AutoRecordDetectedCallsPreferences.setEnabled(false, userDefaults: userDefaults)
        }
        NotificationCenter.default.post(name: .autoCallDetectionPrefsDidChange, object: nil)
    }
}

extension Notification.Name {
    static let autoCallDetectionPrefsDidChange = Notification.Name("autoCallDetectionPrefsDidChange")
}
