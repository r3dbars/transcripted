// MeetingPromptCallQuietTests.swift
// How long a detected-call prompt stays quiet after each answer, what a call's
// end lifts, and what a recording from a call prompt is titled and nudged as.
// Drives the real detector with fixed signals; no calendar, apps or mic.

import Foundation

@MainActor
func testMeetingPromptCallQuiet() async {
    guard #available(macOS 14.0, *) else { return }

    runSuite("Remind me comes back when its two minutes end, not at the next poll") {
        let detector = makeCallQuietDetector()
        defer { detector.stop() }
        let candidate = callQuietCandidate(for: .zoom, evidence: .nativeApp, on: detector)

        let decision = detector.remindSoon(candidate: candidate)

        assertTrue(detector.quietRecheckDeadlines.contains(decision.until),
                   "Remind me re-checks at the end of its own window")
    }

    runSuite("An ignored prompt re-offers when its interval ends, not at the next poll") {
        let detector = makeCallQuietDetector()
        defer { detector.stop() }
        let candidate = callQuietCandidate(for: .zoom, evidence: .nativeApp, on: detector)

        let decision = detector.expire(candidate: candidate)

        assertEqual(decision.kind, .expiredReoffer, "the first ignored countdown re-offers")
        assertTrue(detector.quietRecheckDeadlines.contains(decision.until),
                   "the re-offer re-checks at the end of its interval")
    }

    runSuite("A native call prompt ignored past the cap goes quiet for that call only") {
        let detector = makeCallQuietDetector()
        defer { detector.stop() }
        let candidate = callQuietCandidate(for: .teams, evidence: .nativeApp, on: detector)
        detector.detectedCallSession = liveNativeCall(.teams)

        var decision = detector.expire(candidate: candidate)
        for _ in 0..<MeetingPromptHeuristics.maxPromptExpiryReoffers {
            decision = detector.expire(candidate: candidate)
        }
        assertTrue(decision.kind != .expiredReoffer, "past the cap the prompt goes quiet")
        assertTrue(detector.detectedCallSession?.hasActiveUserDecline(at: Date()) == false,
                   "an ignored prompt is not a decline, so the missed-call nudge can still fire")
        assertEqual(detector.dismissStreak(for: .teams), 0, "an ignored prompt does not grow the Not now streak")

        let endedAt = Date()
        detector.updateDetectedCallSession(signals: [], now: endedAt)

        let graceEnd = endedAt.addingTimeInterval(detector.recordedCallEndGrace)
        assertTrue((detector.runtimeSuppressedUntil[.teams] ?? .distantPast) <= graceEnd,
                   "the call ending lifts the Teams quiet, so the next Teams call prompts")
        assertTrue((detector.snoozedUntil[candidate.id] ?? .distantPast) <= graceEnd,
                   "the call ending lifts the prompt's own quiet too")
    }

    runSuite("A native prompt ignored past the cap after its call ended is quiet only for the grace") {
        let detector = makeCallQuietDetector()
        defer { detector.stop() }
        let candidate = callQuietCandidate(for: .teams, evidence: .nativeApp, on: detector)

        for _ in 0...MeetingPromptHeuristics.maxPromptExpiryReoffers {
            detector.expire(candidate: candidate)
        }

        let graceEnd = Date().addingTimeInterval(detector.recordedCallEndGrace)
        assertTrue((detector.runtimeSuppressedUntil[.teams] ?? .distantPast) <= graceEnd,
                   "with no call going on, the quiet is cut at once")
    }

    runSuite("A native call prompt ignored past the cap stays quiet while a call with its event goes on") {
        let now = Date()
        let detector = makeCallQuietDetector(calendar: [
            callQuietEvent(id: "zoom-hour", provider: .zoom, startsIn: -60, now: now, lasting: 60 * 60),
        ])
        defer { detector.stop() }
        let candidate = callQuietCandidate(for: .zoom, evidence: .nativeApp, on: detector)
        detector.detectedCallSession = liveNativeCall(.zoom)

        for _ in 0...MeetingPromptHeuristics.maxPromptExpiryReoffers {
            detector.expire(candidate: candidate)
        }

        let halfAnHourIn = now.addingTimeInterval(31 * 60)
        assertTrue((detector.snoozedUntil[candidate.id] ?? .distantPast) > halfAnHourIn,
                   "the Zoom prompt doesn't come back halfway through the Zoom event's call")
        assertTrue((detector.runtimeSuppressedUntil[.zoom] ?? .distantPast) > halfAnHourIn,
                   "Zoom stays quiet for the rest of that call")
        assertTrue(detector.detectedCallSession?.hasActiveUserDecline(at: now) == false,
                   "it is still not a decline")
    }

    runSuite("A native call prompt ignored past the cap stays quiet when the call comes back after a signal gap") {
        let detector = makeCallQuietDetector()
        defer { detector.stop() }
        let candidate = callQuietCandidate(for: .zoom, evidence: .nativeApp, on: detector)
        let zoomOnMic: [(provider: MeetingPromptProvider, reason: MeetingPromptReason)] = [(.zoom, .micInput)]
        detector.updateDetectedCallSession(signals: zoomOnMic, now: Date())

        for _ in 0...MeetingPromptHeuristics.maxPromptExpiryReoffers {
            detector.expire(candidate: candidate)
        }

        let gapAt = Date()
        detector.updateDetectedCallSession(signals: [], now: gapAt)
        detector.updateDetectedCallSession(signals: zoomOnMic, now: gapAt.addingTimeInterval(5))

        let afterGrace = gapAt.addingTimeInterval(detector.recordedCallEndGrace + 1)
        assertTrue((detector.snoozedUntil[candidate.id] ?? .distantPast) > afterGrace,
                   "the same call back after a signal gap doesn't prompt again a minute later")
        assertTrue((detector.runtimeSuppressedUntil[.zoom] ?? .distantPast) > afterGrace,
                   "Zoom stays quiet through the gap")
        assertTrue(detector.detectedCallSession?.hasActiveUserDecline(at: gapAt) == false,
                   "carrying the quiet over doesn't turn it into a decline")

        let endedAt = gapAt.addingTimeInterval(10 * 60)
        detector.updateDetectedCallSession(signals: [], now: endedAt)
        let graceEnd = endedAt.addingTimeInterval(detector.recordedCallEndGrace)
        assertTrue((detector.snoozedUntil[candidate.id] ?? .distantPast) <= graceEnd,
                   "the call's real end still lifts the quiet, so the next Zoom call prompts")
    }

    runSuite("Not now on a browser call backs off 30 minutes, not until the next Meet event") {
        let now = Date()
        let detector = makeCallQuietDetector(calendar: [
            callQuietEvent(id: "later-meet", provider: .googleMeet, startsIn: 6 * 60 * 60, now: now),
        ])
        defer { detector.stop() }
        let candidate = callQuietCandidate(for: .googleMeet, evidence: .micOnly, on: detector)

        let decision = detector.dismiss(candidate: candidate)

        assertTrue(decision.kind != .runtimeUntilNextCalendar, "a call happening now does not wait for the calendar")
        assertTrue(decision.until <= now.addingTimeInterval(MeetingPromptHeuristics.defaultRuntimeDismissFallbackInterval + 60),
                   "the browser call prompts again after the normal 30 minutes")
    }

    runSuite("Hanging up a recorded FaceTime call doesn't bring up 'FaceTime is open'") {
        let detector = makeCallQuietDetector()
        defer { detector.stop() }
        let candidate = callQuietCandidate(for: .facetime, evidence: .nativeApp, on: detector)
        detector.detectedCallSession = liveNativeCall(.facetime)
        detector.markAccepted(candidate: candidate)

        let endedAt = Date()
        detector.updateDetectedCallSession(signals: [], now: endedAt)
        let afterGrace = endedAt.addingTimeInterval(detector.recordedCallEndGrace + 1)

        assertTrue((detector.runtimeSuppressedUntil[.facetime] ?? .distantPast) < afterGrace,
                   "the next FaceTime call still prompts after the grace")
        assertTrue(openAppReminders(for: .facetime, on: detector, at: afterGrace).isEmpty,
                   "the app left open after the call is not offered for recording")
    }

    runSuite("A FaceTime call turned down doesn't bring up 'FaceTime is open' when it ends") {
        let detector = makeCallQuietDetector()
        defer { detector.stop() }
        let candidate = callQuietCandidate(for: .facetime, evidence: .nativeApp, on: detector)
        detector.detectedCallSession = liveNativeCall(.facetime)
        detector.dismiss(candidate: candidate)

        let endedAt = Date()
        detector.updateDetectedCallSession(signals: [], now: endedAt)
        let afterGrace = endedAt.addingTimeInterval(detector.recordedCallEndGrace + 1)

        assertTrue((detector.runtimeSuppressedUntil[.facetime] ?? .distantPast) < afterGrace,
                   "the next FaceTime call still prompts after the grace")
        assertTrue(openAppReminders(for: .facetime, on: detector, at: afterGrace).isEmpty,
                   "the app left open after the call is not offered for recording")
    }

    runSuite("A recording from a call prompt takes a calendar title only from that call's provider") {
        let now = Date()
        let detector = makeCallQuietDetector(calendar: [
            callQuietEvent(id: "zoom-now", provider: .zoom, startsIn: 0, now: now),
            callQuietEvent(id: "meet-now", provider: .googleMeet, startsIn: 0, now: now),
        ])
        defer { detector.stop() }
        let zoomCall = callQuietCandidate(for: .zoom, evidence: .nativeApp, on: detector)
        let faceTimeCall = callQuietCandidate(for: .facetime, evidence: .nativeApp, on: detector)
        let unnamedBrowserCall = callQuietCandidate(for: .googleMeet, evidence: .micOnly, on: detector)
        let meetTab = callQuietCandidate(for: .googleMeet, evidence: .tabTitle, on: detector)

        assertEqual(detector.currentSuggestedTranscriptTitle(for: zoomCall, now: now), "Zoom sync",
                    "a Zoom call takes the Zoom event's title")
        assertEqual(detector.currentSuggestedTranscriptTitle(for: meetTab, now: now), "Meet standup",
                    "a named Meet tab takes the Meet event's title")
        assertNil(detector.currentSuggestedTranscriptTitle(for: faceTimeCall, now: now),
                  "a FaceTime call never borrows another provider's event title")
        assertNil(detector.currentSuggestedTranscriptTitle(for: unnamedBrowserCall, now: now),
                  "a browser call nobody named could be any provider, so it takes no event title")
        assertNotNil(detector.currentSuggestedTranscriptTitle(now: now),
                     "a recording not started from a call prompt still takes the calendar title")
    }

    runSuite("The missed-call nudge names a Meet tab call the way its prompt did") {
        for named in [true, false] {
            let detector = makeCallQuietDetector()
            defer { detector.stop() }
            var nudged: MeetingPromptUnrecordedCall?
            detector.onUnrecordedCallEnded = { nudged = $0 }
            let now = Date()
            var session = MeetingPromptDetector.DetectedCallSession(
                providers: [.googleMeet], seenReasons: [.micInput],
                startedAt: now.addingTimeInterval(-2 * MissedCallNudgePolicy.minimumCallDuration),
                sawMeetingRecording: false, userDeclined: false, promptShown: true
            )
            session.namedBrowserProvider = named ? .googleMeet : nil
            detector.detectedCallSession = session

            detector.updateDetectedCallSession(signals: [], now: now)

            assertEqual(nudged?.isGenericBrowserCall, !named,
                        named ? "a call its tab named as Google Meet is not 'Browser call'"
                              : "a browser call nobody named stays 'Browser call'")
        }
    }
}

@available(macOS 14.0, *)
@MainActor
private func makeCallQuietDetector(
    calendar: [MeetingPromptCalendarEventSnapshot] = []
) -> MeetingPromptDetector {
    let detector = MeetingPromptDetector(
        calendarAccessGranted: { !calendar.isEmpty },
        calendarEventSnapshots: calendar,
        refreshesCalendarEventSnapshots: false,
        fetchCalendarEventSnapshots: { _, _ in calendar },
        learnedBackoffDefaults: nil,
        meetingShortcutDisplay: { "⌥M" }
    )
    detector.isOwnCaptureActive = { false }
    detector.frontmostBundleIDProvider = { nil }
    detector.runningBundleIDsProvider = { [] }
    detector.browserWindowTitlesProvider = { _ in [] }
    detector.callShortcutProvider = { _ in nil }
    return detector
}

@available(macOS 14.0, *)
@MainActor
private func callQuietCandidate(
    for provider: MeetingPromptProvider,
    evidence: MeetingPromptCallEvidence,
    on detector: MeetingPromptDetector
) -> MeetingPromptDetector.Candidate {
    detector.micInputCandidate(for: provider, reason: .micInput, evidence: evidence, now: Date()).candidate
}

@available(macOS 14.0, *)
private func liveNativeCall(_ provider: MeetingPromptProvider) -> MeetingPromptDetector.DetectedCallSession {
    MeetingPromptDetector.DetectedCallSession(
        providers: [provider], activeNativeProviders: [provider], seenReasons: [.micInput], startedAt: Date(),
        sawMeetingRecording: false, userDeclined: false, promptShown: true
    )
}

/// The "<App> is open" reminders the detector would offer with `provider`'s
/// app running and in front at `now`.
@available(macOS 14.0, *)
@MainActor
private func openAppReminders(
    for provider: MeetingPromptProvider,
    on detector: MeetingPromptDetector,
    at now: Date
) -> [MeetingPromptDetector.ScoredCandidate] {
    let bundleID = provider.activeBundleIdentifiers.first ?? ""
    return detector.runtimeReminderCandidates(now: now, runningBundleIDs: [bundleID], frontmostBundleID: bundleID)
}

private func callQuietEvent(
    id: String,
    provider: MeetingPromptProvider,
    startsIn: TimeInterval,
    now: Date,
    lasting duration: TimeInterval = 30 * 60
) -> MeetingPromptCalendarEventSnapshot {
    let (title, link) = provider == .zoom
        ? ("Zoom sync", "https://zoom.us/j/123")
        : ("Meet standup", "https://meet.google.com/abc-defg-hij")
    return MeetingPromptCalendarEventSnapshot(
        id: id,
        title: title,
        startDate: now.addingTimeInterval(startsIn),
        endDate: now.addingTimeInterval(startsIn + duration),
        isAllDay: false,
        url: URL(string: link),
        location: nil,
        notes: nil
    )
}
