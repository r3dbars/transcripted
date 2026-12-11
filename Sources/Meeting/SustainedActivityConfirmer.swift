// SustainedActivityConfirmer.swift
// Pure gate shared by MicActivityMonitor and CameraActivityMonitor: a key is confirmed only
// after it has been continuously active for `sustain` seconds, so momentary blips never prompt.

import Foundation

enum SustainedActivityConfirmer {
    struct Outcome: Equatable {
        /// Keys that have been continuously active for at least `sustain`.
        let confirmed: Set<String>
        /// First-seen timestamps to carry into the next scan. Keys absent from
        /// `raw` are dropped so a key that drops out and returns must re-arm.
        let activeSince: [String: Date]
        /// Earliest moment an as-yet-unconfirmed key will become confirmed, so
        /// the caller can schedule a one-shot re-scan. `nil` when nothing is
        /// pending (everything is either confirmed or inactive).
        let nextDeadline: Date?
    }

    /// Confirms which of `raw`'s keys have been continuously present for at least
    /// `sustain` seconds, given the prior first-seen map.
    ///
    /// - A `sustain` of `0` (or negative) confirms everything immediately, which
    ///   preserves the pre-sustain "emit on first sight" behavior when desired.
    /// - First-seen is the earliest scan a key appeared in; it only resets when
    ///   the key drops out of `raw` entirely.
    static func confirm(
        raw: Set<String>,
        activeSince: [String: Date],
        now: Date,
        sustain: TimeInterval
    ) -> Outcome {
        var updatedSince: [String: Date] = [:]
        var confirmed: Set<String> = []
        var nextDeadline: Date?

        for key in raw {
            let since = activeSince[key] ?? now
            updatedSince[key] = since
            if now.timeIntervalSince(since) >= sustain {
                confirmed.insert(key)
            } else {
                let deadline = since.addingTimeInterval(sustain)
                nextDeadline = nextDeadline.map { min($0, deadline) } ?? deadline
            }
        }

        return Outcome(confirmed: confirmed, activeSince: updatedSince, nextDeadline: nextDeadline)
    }
}
