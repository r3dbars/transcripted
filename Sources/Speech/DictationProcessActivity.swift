// DictationProcessActivity.swift
// Reference-counted App Nap suppression for the length of a dictation
// session.
//
// Keeps a hidden menubar app from being napped while the mic starts, without
// stealing focus. `.userInitiatedAllowingIdleSystemSleep` leaves the machine's
// sleep policy alone; `.latencyCritical` suppresses timer coalescing for audio
// capture. Refcounted and balanced on `isDictating` transitions, so every path
// that ends a session releases it.

import Foundation

@MainActor
final class DictationProcessActivity {
    static let shared = DictationProcessActivity()

    static let activityOptions: ProcessInfo.ActivityOptions = [
        .userInitiatedAllowingIdleSystemSleep,
        .latencyCritical,
    ]

    private var activity: NSObjectProtocol?
    private var holders = 0

    private init() {}

    var holderCount: Int { holders }

    /// Take (or join) the assertion. Safe to call before any audio work and
    /// cheap when App Nap is not engaged.
    func acquire(reason: String) {
        holders += 1
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(options: Self.activityOptions, reason: reason)
    }

    /// Release one holder. The assertion ends when the last one lets go.
    func release() {
        guard holders > 0 else { return }
        holders -= 1
        guard holders == 0, let activity else { return }
        ProcessInfo.processInfo.endActivity(activity)
        self.activity = nil
    }
}
