// CallSpeakerReaderTelemetry.swift
// One anonymous analytics event per finished recording
// (`meeting_call_reader_finished`) saying how the call-app speaker reader
// did, so the field can tell whether it works per app kind. Pure: built from
// `CallSpeakerRecorderSummary` plus the live setting and Accessibility state
// at the end; `track` is injectable.
//
// Payload: enums, booleans and coarse buckets only. Never names, window
// titles, meeting codes, bundle IDs or raw counts. Key names avoid the
// sanitizer's dropped fragments ("name", "title", "speaker", "error", ...);
// `check-telemetry-keys.py` proves it. Respects the analytics toggle through
// `AnalyticsReporter.track`, like every other event.

import Foundation

enum CallSpeakerReaderTelemetry {
    static let eventName = "meeting_call_reader_finished"

    /// The app kind for the event: the one whose tiles most polls showed,
    /// else the one whose meeting-titled window most polls found.
    static func callApp(_ summary: CallSpeakerRecorderSummary) -> CallSpeakerApp? {
        dominantApp(summary.tilePolls) ?? dominantApp(summary.meetingWindowPolls)
    }

    static func appKind(_ app: CallSpeakerApp?) -> String {
        switch app {
        case .zoom: return "zoom"
        case .teamsDesktop: return "teams_desktop"
        case .slack: return "slack"
        case .browserMeet: return "browser_meet"
        case .browserTeams: return "browser_teams"
        case .browserZoom: return "browser_zoom"
        case nil: return "none"
        }
    }

    static func outcome(_ status: CallSpeakerSnapshot.Status) -> String {
        switch status {
        case .speakingIndicator: return "speaking_indicator"
        case .rosterOnly: return "roster_only"
        case .noTiles: return "no_tiles"
        case .noWindow: return "no_window"
        case .multipleWindows: return "multiple_windows"
        case .windowsDisagree: return "windows_disagree"
        case .truncated: return "truncated"
        case .incompleteScan: return "incomplete_scan"
        }
    }

    /// Tie order for the dominant outcome: the most informative wins.
    static let outcomePriority: [CallSpeakerSnapshot.Status] = [
        .speakingIndicator, .rosterOnly, .noTiles, .truncated, .incompleteScan,
        .windowsDisagree, .multipleWindows, .noWindow,
    ]

    static func dominantApp(_ polls: [CallSpeakerApp: Int]) -> CallSpeakerApp? {
        var best: CallSpeakerApp?
        for app in CallSpeakerApp.allCases {
            guard let count = polls[app], count > 0 else { continue }
            if best.map({ count > (polls[$0] ?? 0) }) ?? true { best = app }
        }
        return best
    }

    /// The most common poll status; with no polls, why there were none:
    /// `gated` (setting off or no Accessibility), `no_app` (no supported
    /// app or browser running), or `none` (stopped before the first read).
    static func dominantOutcome(_ summary: CallSpeakerRecorderSummary) -> String {
        var best: CallSpeakerSnapshot.Status?
        for status in outcomePriority {
            guard let count = summary.statusCounts[status], count > 0 else { continue }
            if best.map({ count > (summary.statusCounts[$0] ?? 0) }) ?? true { best = status }
        }
        if let best { return outcome(best) }
        if summary.gatedChecks > 0 { return "gated" }
        if summary.noAppChecks > 0 { return "no_app" }
        return "none"
    }

    /// The reason code that most often withheld a poll or cut a window short
    /// (`ax_25204`, `deadline`, `node_cap`, ...), or `none`.
    static func topScanIssue(_ diagnostics: CallSpeakerScanDiagnostics) -> String {
        var counts: [String: Int] = [:]
        for (issue, count) in diagnostics.incompleteness { counts[issue.logKey, default: 0] += count }
        for (issue, count) in diagnostics.truncations { counts[issue.logKey, default: 0] += count }
        let top = counts.max { lhs, rhs in lhs.value == rhs.value ? lhs.key > rhs.key : lhs.value < rhs.value }
        return top?.key ?? "none"
    }

    static func rosterBucket(_ count: Int) -> String {
        switch count {
        case ..<1: return "0"
        case 1: return "1"
        case 2: return "2"
        case 3...5: return "3_5"
        default: return "6_plus"
        }
    }

    static func intervalsBucket(_ count: Int) -> String {
        switch count {
        case ..<1: return "0"
        case 1...5: return "1_5"
        case 6...20: return "6_20"
        case 21...100: return "21_100"
        default: return "over_100"
        }
    }

    static func pollsBucket(_ count: Int) -> String {
        switch count {
        case ..<1: return "0"
        case 1...10: return "1_10"
        case 11...60: return "11_60"
        case 61...300: return "61_300"
        default: return "over_300"
        }
    }

    /// A gate (setting, Accessibility) over the recording: `true` when on at
    /// the end and never seen off, `false` when off at the end and never seen
    /// on, `partial` when it changed (seen both ways, or the end differs from
    /// what the loop saw). A recording stopped before its first check
    /// reports the end value.
    static func gateState(onChecks: Int, offChecks: Int, atEnd: Bool) -> String {
        if atEnd && offChecks == 0 { return "true" }
        if !atEnd && onChecks == 0 { return "false" }
        return "partial"
    }

    /// The event's properties. `axTrusted` and `hintsEnabled` are the live
    /// values when the recording ended.
    static func properties(summary: CallSpeakerRecorderSummary, axTrusted: Bool, hintsEnabled: Bool) -> [String: String] {
        func flag(_ value: Bool) -> String { value ? "true" : "false" }
        return [
            "call_app_kind": appKind(callApp(summary)),
            "reader_outcome": dominantOutcome(summary),
            "roster_seen": flag(summary.rosterCount > 0),
            "roster_size_bucket": rosterBucket(summary.rosterCount),
            "indicator_seen": flag(summary.sawSpeakingIndicator),
            "intervals_bucket": intervalsBucket(summary.intervalCount),
            "ax_trusted": gateState(onChecks: summary.trustedChecks, offChecks: summary.untrustedChecks, atEnd: axTrusted),
            "hints_enabled": gateState(
                onChecks: summary.preferenceOnChecks, offChecks: summary.preferenceOffChecks, atEnd: hintsEnabled
            ),
            "polls_bucket": pollsBucket(summary.polls),
            "scan_issue": topScanIssue(summary.scanDiagnostics),
        ]
    }

    /// Sends the event for a finished recording. Tests pass `track`.
    static func track(
        summary: CallSpeakerRecorderSummary,
        axTrusted: Bool,
        hintsEnabled: Bool,
        track: ((String, [String: String]) -> Void)? = nil
    ) {
        let props = properties(summary: summary, axTrusted: axTrusted, hintsEnabled: hintsEnabled)
        guard let track else {
            AnalyticsReporter.track("meeting_call_reader_finished", properties: props)
            return
        }
        track(eventName, props)
    }
}
