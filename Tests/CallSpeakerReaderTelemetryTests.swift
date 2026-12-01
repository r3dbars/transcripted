// CallSpeakerReaderTelemetryTests.swift
// Promise: each finished recording sends one anonymous event saying how the
// call-app speaker reader did: the app kind it found most, the most common
// outcome, coarse buckets and flags, and the top reason a read was cut
// short. Every value is a fixed enum or bucket; the payload never carries a
// participant or meeting name, and every key survives the analytics
// sanitizer. All names are fictional.

import Foundation

func testCallSpeakerReaderTelemetry() {
    runSuite("CallSpeakerReaderTelemetry: a Zoom call with a speaking indicator") {
        var summary = CallSpeakerRecorderSummary()
        summary.polls = 120
        summary.statusCounts = [.speakingIndicator: 70, .rosterOnly: 40, .noWindow: 10]
        summary.intervalCount = 12
        summary.rosterCount = 4
        summary.sawSpeakingIndicator = true
        summary.meetingWindowPolls = [.zoom: 110, .browserMeet: 3]
        summary.tilePolls = [.zoom: 110]
        summary.preferenceOnChecks = 120
        summary.trustedChecks = 120
        summary.scanDiagnostics.truncations = [.nodeCap: 2]
        summary.scanDiagnostics.incompleteness = [.ax(.cannotComplete): 5]

        let props = CallSpeakerReaderTelemetry.properties(summary: summary, axTrusted: true, hintsEnabled: true)
        assertEqual(props, [
            "call_app_kind": "zoom",
            "reader_outcome": "speaking_indicator",
            "roster_seen": "true",
            "roster_size_bucket": "3_5",
            "indicator_seen": "true",
            "intervals_bucket": "6_20",
            "ax_trusted": "true",
            "hints_enabled": "true",
            "polls_bucket": "61_300",
            "scan_issue": "ax_25204",
        ])
    }

    runSuite("CallSpeakerReaderTelemetry: tiles decide the app kind over empty meeting windows") {
        var summary = CallSpeakerRecorderSummary()
        summary.meetingWindowPolls = [.teamsDesktop: 50, .slack: 50, .zoom: 20]
        summary.tilePolls = [.zoom: 20]
        assertEqual(CallSpeakerReaderTelemetry.callApp(summary), .zoom,
                    "a leftover Teams window or a huddle-titled Slack window without tiles doesn't win")
        summary.tilePolls = [:]
        assertEqual(CallSpeakerReaderTelemetry.callApp(summary), .teamsDesktop, "no tiles anywhere: the most-seen meeting window")
        assertEqual(CallSpeakerReaderTelemetry.callApp(CallSpeakerRecorderSummary()), nil)
    }

    runSuite("CallSpeakerReaderTelemetry: setting and Accessibility are true, false or partial") {
        typealias T = CallSpeakerReaderTelemetry
        assertEqual(T.gateState(onChecks: 40, offChecks: 0, atEnd: true), "true")
        assertEqual(T.gateState(onChecks: 0, offChecks: 40, atEnd: false), "false")
        assertEqual(T.gateState(onChecks: 0, offChecks: 0, atEnd: false), "false",
                    "stopped before the first check with it off: the end value")
        assertEqual(T.gateState(onChecks: 0, offChecks: 0, atEnd: true), "true")
        assertEqual(T.gateState(onChecks: 300, offChecks: 1, atEnd: true), "partial",
                    "turned on a few seconds in: not a whole-call false")
        assertEqual(T.gateState(onChecks: 40, offChecks: 0, atEnd: false), "partial",
                    "revoked after the loop's last check, before the end")
        assertEqual(T.gateState(onChecks: 0, offChecks: 4, atEnd: true), "partial")
    }

    runSuite("CallSpeakerReaderTelemetry: no reads say why") {
        var gated = CallSpeakerRecorderSummary()
        gated.gatedChecks = 30
        gated.untrustedChecks = 30
        gated.preferenceOnChecks = 30
        let gatedProps = CallSpeakerReaderTelemetry.properties(summary: gated, axTrusted: false, hintsEnabled: true)
        assertEqual(gatedProps["reader_outcome"], "gated")
        assertEqual(gatedProps["ax_trusted"], "false", "Accessibility was missing")
        assertEqual(gatedProps["hints_enabled"], "true")
        assertEqual(gatedProps["call_app_kind"], "none")
        assertEqual(gatedProps["polls_bucket"], "0")
        assertEqual(gatedProps["scan_issue"], "none")

        var off = CallSpeakerRecorderSummary()
        off.gatedChecks = 3
        off.preferenceOffChecks = 3
        off.trustedChecks = 3
        assertEqual(CallSpeakerReaderTelemetry.properties(summary: off, axTrusted: true, hintsEnabled: false)["hints_enabled"], "false",
                    "the setting was off the whole recording")

        var noApp = CallSpeakerRecorderSummary()
        noApp.noAppChecks = 4
        assertEqual(CallSpeakerReaderTelemetry.properties(summary: noApp, axTrusted: true, hintsEnabled: true)["reader_outcome"], "no_app")
        assertEqual(CallSpeakerReaderTelemetry.properties(summary: CallSpeakerRecorderSummary(), axTrusted: true, hintsEnabled: true)["reader_outcome"], "none")
    }

    runSuite("CallSpeakerReaderTelemetry: ties and every enum value are stable") {
        assertEqual(CallSpeakerReaderTelemetry.dominantApp([.slack: 5, .browserTeams: 5]), .slack,
                    "ties go to the earlier app kind")
        assertEqual(CallSpeakerReaderTelemetry.dominantApp([:]), nil)
        var tie = CallSpeakerRecorderSummary()
        tie.statusCounts = [.noWindow: 8, .rosterOnly: 8]
        assertEqual(CallSpeakerReaderTelemetry.dominantOutcome(tie), "roster_only", "ties go to the more informative outcome")

        let kinds = (CallSpeakerApp.allCases.map { Optional($0) } + [nil]).map(CallSpeakerReaderTelemetry.appKind)
        assertEqual(kinds, ["zoom", "teams_desktop", "slack", "browser_meet", "browser_teams", "browser_zoom", "none"])
        let outcomes = CallSpeakerSnapshot.Status.allCases.map(CallSpeakerReaderTelemetry.outcome)
        assertEqual(Set(outcomes).count, CallSpeakerSnapshot.Status.allCases.count)
        assertEqual(Set(CallSpeakerReaderTelemetry.outcomePriority), Set(CallSpeakerSnapshot.Status.allCases),
                    "every status has a tie rank")

        assertEqual([0, 1, 2, 3, 5, 6, 40].map(CallSpeakerReaderTelemetry.rosterBucket), ["0", "1", "2", "3_5", "3_5", "6_plus", "6_plus"])
        assertEqual([0, 1, 5, 6, 20, 21, 100, 101].map(CallSpeakerReaderTelemetry.intervalsBucket),
                    ["0", "1_5", "1_5", "6_20", "6_20", "21_100", "21_100", "over_100"])
        assertEqual([0, 1, 10, 11, 60, 61, 300, 301].map(CallSpeakerReaderTelemetry.pollsBucket),
                    ["0", "1_10", "1_10", "11_60", "11_60", "61_300", "61_300", "over_300"])
    }

    runSuite("CallSpeakerReaderTelemetry: the top scan issue") {
        var diagnostics = CallSpeakerScanDiagnostics()
        diagnostics.truncations = [.deadline: 3]
        diagnostics.incompleteness = [.deadline: 1, .windowCap: 3]
        assertEqual(CallSpeakerReaderTelemetry.topScanIssue(diagnostics), "deadline", "truncated and incomplete counts add up")
        diagnostics = CallSpeakerScanDiagnostics()
        diagnostics.incompleteness = [.nodeCap: 2, .windowCap: 2]
        assertEqual(CallSpeakerReaderTelemetry.topScanIssue(diagnostics), "node_cap", "ties break alphabetically")

        var summary = CallSpeakerRecorderSummary()
        summary.scanDiagnostics.skippedElements = [.ax(.invalidUIElement): 9]
        let props = CallSpeakerReaderTelemetry.properties(summary: summary, axTrusted: true, hintsEnabled: true)
        assertEqual(props["scan_issue"], "none", "skipped elements never withheld a poll")
    }

    runSuite("CallSpeakerReaderTelemetry: the payload carries no names and keeps its keys") {
        var summary = CallSpeakerRecorderSummary()
        summary.polls = 9
        summary.rosterCount = 2
        summary.statusCounts = [.rosterOnly: 9]
        summary.meetingWindowPolls = [.browserMeet: 9]
        var sent: [(String, [String: String])] = []
        CallSpeakerReaderTelemetry.track(summary: summary, axTrusted: true, hintsEnabled: true) { sent.append(($0, $1)) }
        assertEqual(sent.count, 1, "one event per recording")
        assertEqual(sent.first?.0, "meeting_call_reader_finished")
        let props = sent.first?.1 ?? [:]
        for value in props.values {
            assertTrue(value.range(of: "^[a-z0-9_]+$", options: .regularExpression) != nil,
                       "\"\(value)\" is an enum or bucket, never free text")
        }
        let sanitized = AnalyticsPayloadSanitizer.sanitizeProperties(props, allowedKeys: Set(props.keys))
        assertEqual(sanitized, props, "no key is dropped by a sensitive fragment and no value is rewritten")
        let policy = AnalyticsEventPolicy.policy(forEvent: "meeting_call_reader_finished")
        assertEqual(policy?.allowedProperties, Set(props.keys), "the registry allows exactly these keys")
    }
}
