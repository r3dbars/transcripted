// MeetingPromptDetectorTests.swift
// Core automatic meeting detection state machine, dismiss/remind/cooldown/expire
// transitions, split offers, and opt-in auto-record policy against
// Sources/Meeting/ types (zero live EventKit or NSWorkspace reads).

import Foundation

@MainActor
func testMeetingPromptDetector() async {
    guard #available(macOS 14.0, *) else { return }

    runSuite("MeetingPromptDetector — remindSoon vs dismiss backoff and all-day calendar filtering") {
        let now = Date()
        let detector = makeIsolatedDetector(
            calendarAccessGranted: { true },
            calendarEventSnapshots: [
                makeCalendarSnapshot(id: "all-day", provider: .webex, startsIn: 600, duration: 24 * 3600, isAllDay: true, now: now),
                makeCalendarSnapshot(id: "real-meeting", provider: .webex, startsIn: 3 * 3600, duration: 1800, isAllDay: false, now: now),
            ],
            refreshesCalendarEventSnapshots: false
        )

        let calendarCandidate = makeCandidate(id: "calendar:design", provider: .zoom, source: .calendarEvent)
        let remindCal = detector.remindSoon(candidate: calendarCandidate)
        assertEqual(remindCal.kind, .calendarShortReminder, "calendar remind-soon stays distinct from full dismiss")
        assertTrue(remindCal.until.timeIntervalSince(now) < 10 * 60, "short reminder stays well below full dismiss")

        let dismissCal = detector.dismiss(candidate: makeCandidate(id: "calendar:not-now", provider: .zoom, source: .calendarEvent))
        assertEqual(dismissCal.kind, .calendarDefault)
        assertTrue(dismissCal.until.timeIntervalSince(now) > 25 * 60, "Not now keeps the longer calendar dismissal")

        let runtimeWebex = makeCandidate(id: "runtime:webex", provider: .webex, source: .runtimeApp)
        let remindRuntime = detector.remindSoon(candidate: runtimeWebex)
        assertEqual(remindRuntime.kind, .runtimeShortReminder)

        let dismissRuntime = detector.dismiss(candidate: makeCandidate(id: "runtime:webex-dismiss", provider: .webex, source: .runtimeApp))
        let expectedResume = now.addingTimeInterval(3 * 3600 - MeetingPromptHeuristics.calendarReminderLeadTime)
        assertTrue(
            abs(dismissRuntime.until.timeIntervalSince(expectedResume)) < 5,
            "runtime dismiss skips all-day blocks and resumes at the next real calendar meeting"
        )
    }

    await runSuite("MeetingPromptDetector — ad-hoc mic, audio output, camera, and suppression gates") {
        let detector = makeIsolatedDetector(meetingShortcutDisplay: { "⌃⌥M" })
        let box = DetectorBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }
        detector.onPromptSuppressed = { suppression in
            box.suppression = suppression
            box.suppressionCount += 1
        }

        // Disabled gate suppresses stale mic callbacks.
        detector.isAutoDetectEnabled = { false }
        detector.updateMicInputUsers(["us.zoom.xos"])
        await detector.waitUntilEvaluationsSettle()
        assertEqual(box.promptCount, 0)
        assertEqual(box.suppression?.reason, .micInputDisabled)

        // Own capture active suppresses ad-hoc prompt coarsely.
        detector.isAutoDetectEnabled = { true }
        detector.ownCaptureActivity = { .meetingRecording }
        detector.updateMicInputUsers([])
        await detector.waitUntilEvaluationsSettle()
        detector.updateMicInputUsers(["us.zoom.xos"])
        await detector.waitUntilEvaluationsSettle()
        assertEqual(box.promptCount, 0)
        assertEqual(box.suppression?.reason, .ownCaptureActive)
        assertEqual(box.suppression?.captureActivity, .meetingRecording)

        // Clearing own capture allows a live native Zoom call to prompt once with custom shortcut.
        detector.ownCaptureActivity = { .none }
        detector.shouldSkipPromptEvaluation = { false }
        await detector.evaluate()
        assertEqual(box.promptCount, 1, "native Zoom mic prompts once own capture clears")
        assertEqual(box.candidate?.provider, .zoom)
        assertEqual(box.candidate?.callEvidence, .nativeApp)
        assertTrue(box.candidate?.detail.contains("⌃⌥M") == true, "prompt names user's meeting shortcut")

        // Pending cooldown survives mute/unmute edge and avoids duplicate prompt during one call.
        detector.updateMicInputUsers([])
        await detector.waitUntilEvaluationsSettle()
        detector.updateMicInputUsers(["us.zoom.xos"])
        await detector.waitUntilEvaluationsSettle()
        assertEqual(box.promptCount, 1, "pending cooldown must survive brief mic inactive edge")

        // Camera-on with no call app frontmost stays quiet; listen-only native output prompts without mic.
        let outputDetector = makeIsolatedDetector()
        let outBox = DetectorBox()
        outputDetector.onPromptRequest = { candidate in
            outBox.candidate = candidate
            outBox.promptCount += 1
            return .presented
        }
        outputDetector.updateCameraInUse(true)
        await outputDetector.waitUntilEvaluationsSettle()
        assertEqual(outBox.promptCount, 0, "camera alone without a call app frontmost stays quiet")

        outputDetector.updateCameraInUse(false)
        outputDetector.updateAudioOutputUsers(["com.microsoft.teams2"])
        await outputDetector.waitUntilEvaluationsSettle()
        assertEqual(outBox.promptCount, 1, "listen-only native Teams audio output prompts without mic")
        assertEqual(outBox.candidate?.provider, .teams)
        assertEqual(outBox.candidate?.reason, .audioOutput)
    }

    await runSuite("MeetingPromptDetector — Auto-detect calls off stops calendar and open-app reminders, keeps titles and split offers") {
        let now = Date()

        // A calendar meeting about to start.
        let calendarDetector = makeIsolatedDetector(
            calendarAccessGranted: { true },
            calendarEventSnapshots: [makeCalendarSnapshot(id: "standup", provider: .zoom, startsIn: 30, now: now)],
            refreshesCalendarEventSnapshots: false
        )
        let calendarBox = DetectorBox()
        calendarDetector.onPromptRequest = { candidate in
            calendarBox.candidate = candidate
            calendarBox.promptCount += 1
            return .presented
        }
        calendarDetector.isAutoDetectEnabled = { false }
        await calendarDetector.evaluate()
        assertEqual(calendarBox.promptCount, 0, "a calendar meeting must not remind while Auto-detect calls is off")
        assertEqual(calendarDetector.currentSuggestedTranscriptTitle(now: now), "Design review", "a recording still takes the calendar title")

        // While recording, the next calendar meeting is still offered as a split.
        var offeredIDs: [String] = []
        calendarDetector.shouldSkipPromptEvaluation = { true }
        calendarDetector.onSplitRequest = { candidates in
            offeredIDs = candidates.map(\.id)
            return !candidates.isEmpty
        }
        await calendarDetector.evaluate()
        assertEqual(offeredIDs, ["calendar:standup"], "split offers don't depend on Auto-detect calls")
        assertEqual(calendarBox.promptCount, 0)

        // Back on: the same meeting reminds, so the off state left no cooldown.
        calendarDetector.shouldSkipPromptEvaluation = { false }
        calendarDetector.isAutoDetectEnabled = { true }
        await calendarDetector.evaluate()
        assertEqual(calendarBox.promptCount, 1, "turning Auto-detect calls back on brings the calendar reminder back")
        assertEqual(calendarBox.candidate?.source, .calendarEvent)

        // Off then on again with that prompt unanswered: it comes back. After a Not now it doesn't.
        calendarDetector.clearUnansweredPrompts()
        await calendarDetector.evaluate()
        assertEqual(calendarBox.promptCount, 2, "an unanswered reminder comes back after the switch goes off and on")
        if let shown = calendarBox.candidate { _ = calendarDetector.dismiss(candidate: shown) }
        calendarDetector.clearUnansweredPrompts()
        await calendarDetector.evaluate()
        assertEqual(calendarBox.promptCount, 2, "a Not now stays quiet through the switch going off and on")

        // Webex open in front, with no calendar and no live call.
        let appDetector = makeIsolatedDetector()
        appDetector.runningBundleIDsProvider = { ["com.cisco.webexmeetingsapp"] }
        appDetector.frontmostBundleIDProvider = { "com.cisco.webexmeetingsapp" }
        let appBox = DetectorBox()
        appDetector.onPromptRequest = { candidate in
            appBox.candidate = candidate
            appBox.promptCount += 1
            return .presented
        }
        appDetector.isAutoDetectEnabled = { false }
        await appDetector.evaluate()
        assertEqual(appBox.promptCount, 0, "an open call app must not remind while Auto-detect calls is off")
        appDetector.isAutoDetectEnabled = { true }
        await appDetector.evaluate()
        assertEqual(appBox.promptCount, 1, "the open-app reminder comes back with Auto-detect calls on")
        assertEqual(appBox.candidate?.provider, .webex)

        // An auto-start that fails after the switch went off doesn't fall back to a prompt.
        var fallbackCount = 0
        appDetector.onPromptFallback = { _ in
            fallbackCount += 1
            return .presented
        }
        let failedStart = makeCandidate(id: "mic:zoom", provider: .zoom, source: .runtimeApp, reason: .micInput, evidence: .nativeApp)
        appDetector.isAutoDetectEnabled = { false }
        appDetector.recoverFailedAutoStart(candidate: failedStart)
        assertEqual(fallbackCount, 0, "a failed auto-start must not prompt while Auto-detect calls is off")
        appDetector.isAutoDetectEnabled = { true }
        appDetector.recoverFailedAutoStart(candidate: failedStart)
        assertEqual(fallbackCount, 1, "a failed auto-start still falls back to the prompt when it's on")
    }

    await runSuite("MeetingPromptDetector — browser Meet tab prompts immediately while non-call sites stay quiet") {
        let detector = makeIsolatedDetector()
        let box = DetectorBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }
        detector.onPromptSuppressed = { suppression in
            box.suppression = suppression
            box.suppressionCount += 1
        }

        // Known non-call site (ChatGPT voice) suppresses as notACall.
        detector.browserWindowTitlesProvider = { _ in
            [BrowserWindowTitle(title: "ChatGPT - Google Chrome", isFocused: true, isSystemFront: true)]
        }
        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await detector.waitUntilEvaluationsSettle()
        assertEqual(box.promptCount, 0, "voice assistant tab must not prompt as a meeting")
        assertEqual(box.suppression?.reason, .notACall)

        // Focused Meet tab prompts immediately with .tabTitle evidence.
        let meetDetector = makeIsolatedDetector()
        let meetBox = DetectorBox()
        meetDetector.onPromptRequest = { candidate in
            meetBox.candidate = candidate
            meetBox.promptCount += 1
            return .presented
        }
        meetDetector.browserWindowTitlesProvider = { _ in
            [BrowserWindowTitle(title: "Meet - Weekly sync - Google Chrome", isFocused: true, isSystemFront: true)]
        }
        meetDetector.updateMicInputUsers(["com.google.Chrome.helper"])
        await meetDetector.waitUntilEvaluationsSettle()
        assertEqual(meetBox.promptCount, 1, "in-call Meet tab prompts immediately")
        assertEqual(meetBox.candidate?.provider, .googleMeet)
        assertEqual(meetBox.candidate?.callEvidence, .tabTitle)
    }

    runSuite("MeetingPromptDetector — expire re-offers without marking declined, dismissStreak resets on accept, and failed start undoes accept") {
        let detector = makeIsolatedDetector()
        let candidate = makeCandidate(id: "mic:zoom", provider: .zoom, source: .runtimeApp, reason: .micInput, evidence: .nativeApp)

        let firstExpire = detector.expire(candidate: candidate)
        assertEqual(firstExpire.kind, .expiredReoffer, "first unattended expiry schedules a short re-offer")
        assertEqual(detector.dismissStreak(for: .zoom), 0, "expiry does not increment explicit dismiss streak")

        // Exhaust re-offer cap -> quiet fallback without counting as explicit dismiss.
        var lastDecision = firstExpire
        for _ in 0..<MeetingPromptHeuristics.maxPromptExpiryReoffers {
            lastDecision = detector.expire(candidate: candidate)
        }
        assertTrue(lastDecision.kind != .expiredReoffer, "past re-offer cap falls back to quiet dismissal")
        assertEqual(detector.dismissStreak(for: .zoom), 0, "exceeding expiry cap still does not count as explicit dismiss")

        _ = detector.dismiss(candidate: candidate)
        assertEqual(detector.dismissStreak(for: .zoom), 1)
        _ = detector.dismiss(candidate: candidate)
        assertEqual(detector.dismissStreak(for: .zoom), 2)

        detector.markAccepted(candidate: candidate)
        assertEqual(detector.dismissStreak(for: .zoom), 0, "accepting resets dismiss streak")
        assertNotNil(detector.snoozedUntil[candidate.id])

        detector.markRecordStartFailed(candidate: candidate)
        assertNil(detector.snoozedUntil[candidate.id], "failed record start clears record_selected snooze so call can prompt again")
        assertNil(detector.pendingUntil[candidate.id])
    }

    await runSuite("MeetingPromptDetector — next native call prompts after recorded or declined call ends, and split offer surfaces different calendar event") {
        let detector = makeIsolatedDetector()
        detector.recordedCallEndGrace = 0
        let box = DetectorBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        // Live Teams call -> dismiss -> call ends -> next Teams call prompts again.
        detector.updateMicInputUsers(["com.microsoft.teams2"])
        await detector.waitUntilEvaluationsSettle()
        assertEqual(box.promptCount, 1)
        if let first = box.candidate { _ = detector.dismiss(candidate: first) }

        detector.updateMicInputUsers([])
        await detector.waitUntilEvaluationsSettle()
        detector.updateMicInputUsers(["com.microsoft.teams2"])
        await detector.waitUntilEvaluationsSettle()
        assertEqual(box.promptCount, 2, "Not now on a finished native Teams call must not mute the next call")

        // While recording, a different calendar meeting is offered via onSplitRequest.
        let now = Date()
        let splitDetector = makeIsolatedDetector(
            calendarAccessGranted: { true },
            calendarEventSnapshots: [
                makeCalendarSnapshot(id: "event-current", provider: .zoom, startsIn: -60, now: now),
                makeCalendarSnapshot(id: "event-next", provider: .googleMeet, startsIn: 30, now: now),
            ],
            refreshesCalendarEventSnapshots: false
        )
        splitDetector.markAccepted(candidate: makeCandidate(id: "calendar:event-current", provider: .zoom, source: .calendarEvent))
        splitDetector.shouldSkipPromptEvaluation = { true }
        var offeredIDs: [String] = []
        splitDetector.onSplitRequest = { candidates in
            offeredIDs = candidates.map(\.id)
            return !candidates.isEmpty
        }
        await splitDetector.evaluate()
        assertEqual(offeredIDs.count, 1, "only the unrecorded upcoming calendar meeting is offered for split")
        assertTrue(offeredIDs.first?.contains("event-next") == true)
    }

    await runSuite("MeetingAutoRecordPolicy — opt-in auto-start gates, borrowed calendar proof, and Stop/Discard decline") {
        // Off by default -> prompt.
        assertEqual(
            MeetingAutoRecordPolicy.decision(for: autoRecordRequest(enabled: false, evidence: .nativeApp, provider: .zoom)),
            .prompt
        )
        // Native Zoom / Teams with mic + call audio + permissions + hold -> autoStart.
        assertEqual(
            MeetingAutoRecordPolicy.decision(for: autoRecordRequest(evidence: .nativeApp, provider: .zoom)),
            .autoStart
        )
        assertEqual(
            MeetingAutoRecordPolicy.decision(for: autoRecordRequest(evidence: .nativeApp, provider: .teams)),
            .autoStart
        )
        // Silent native mic (Test mic / pre-join), missing permission, other capture, short hold, or blocked call -> prompt.
        assertEqual(
            MeetingAutoRecordPolicy.decision(for: autoRecordRequest(evidence: .nativeApp, provider: .zoom, isPlayingCallAudio: false)),
            .prompt,
            "silent native Zoom mic must not auto-start"
        )
        assertEqual(
            MeetingAutoRecordPolicy.decision(for: autoRecordRequest(evidence: .nativeApp, provider: .zoom, systemAudioGranted: false)),
            .prompt
        )
        assertEqual(
            MeetingAutoRecordPolicy.decision(for: autoRecordRequest(evidence: .nativeApp, provider: .zoom, otherCaptureActive: true)),
            .prompt
        )
        assertEqual(
            MeetingAutoRecordPolicy.decision(for: autoRecordRequest(evidence: .nativeApp, provider: .zoom, evidenceAge: 1)),
            .prompt
        )
        assertEqual(
            MeetingAutoRecordPolicy.decision(for: autoRecordRequest(evidence: .nativeApp, provider: .zoom, autoStartBlockedThisCall: true)),
            .prompt
        )

        // Focused in-call Meet tab with mic + audio -> autoStart; background tab or pre-join lobby -> prompt.
        assertEqual(
            MeetingAutoRecordPolicy.decision(for: autoRecordRequest(evidence: .tabTitle, provider: .googleMeet, isPlayingCallAudio: true)),
            .autoStart
        )
        assertEqual(
            MeetingAutoRecordPolicy.decision(for: autoRecordRequest(evidence: .tabTitle, provider: .googleMeet, isFocusedFrontWindow: false, isPlayingCallAudio: true)),
            .prompt,
            "background Meet tab must never auto-start"
        )
        assertEqual(
            MeetingAutoRecordPolicy.decision(for: autoRecordRequest(evidence: .tabTitle, provider: .googleMeet, isMeetPreJoin: true, isPlayingCallAudio: true)),
            .prompt,
            "Meet pre-join lobby must never auto-start"
        )

        // Explicit Stop/Discard on auto-started recording declines rest of call; manual or automatic stops do not.
        for stop in ["hotkey_toggle", "overlay_stop_button", "menu_bar_stop_button"] {
            assertTrue(MeetingAutoRecordPolicy.recordsDeclineOnEnd(wasAutoStarted: true, stopReason: stop))
        }
        assertTrue(MeetingAutoRecordPolicy.recordsDeclineOnEnd(wasAutoStarted: true, cancelReason: "discard_button"))
        assertFalse(MeetingAutoRecordPolicy.recordsDeclineOnEnd(wasAutoStarted: true, stopReason: "detected_call_end_timeout"))
        assertFalse(MeetingAutoRecordPolicy.recordsDeclineOnEnd(wasAutoStarted: false, stopReason: "hotkey_toggle"))

        // End-to-end detector check: calendar event + background Zoom tab keeps callEvidence == .none and stays a prompt.
        let now = Date()
        let calDetector = makeIsolatedDetector(
            calendarAccessGranted: { true },
            calendarEventSnapshots: [makeCalendarSnapshot(id: "sched-zoom", provider: .zoom, startsIn: 30, now: now)],
            refreshesCalendarEventSnapshots: false
        )
        calDetector.isAutoRecordEnabled = { true }
        calDetector.autoRecordEvidenceHoldDuration = 0
        calDetector.browserMicSince = now.addingTimeInterval(-MeetingAutoRecordPolicy.evidenceHoldDuration)
        calDetector.browserWindowTitlesProvider = { _ in
            [BrowserWindowTitle(title: "Zoom Meeting - Google Chrome", isFocused: false, isSystemFront: false)]
        }
        let calBox = DetectorBox()
        calDetector.onPromptRequest = { candidate in
            calBox.candidate = candidate
            let decision = DetectedMeetingPromptWiring.autoRecordDecision(
                for: candidate,
                otherCaptureActive: false,
                autoRecordEnabled: true,
                microphoneGranted: true,
                systemAudioGranted: true
            )
            if decision == .autoStart {
                calBox.autoStartCount += 1
                return .autoStarted
            }
            calBox.promptCount += 1
            return .presented
        }
        calDetector.updateMicInputUsers(["com.google.Chrome.helper"])
        await calDetector.waitUntilEvaluationsSettle()
        assertEqual(calBox.autoStartCount, 0, "calendar invite plus background Zoom web tab must stay a prompt")
        assertEqual(calBox.promptCount, 1)
        assertEqual(calBox.candidate?.source, .calendarEvent)
        assertEqual(calBox.candidate?.callEvidence, Optional(MeetingPromptCallEvidence.none))
        assertEqual(calBox.candidate?.borrowedProofSource, .tabTitle)
    }
}

@available(macOS 14.0, *)
@MainActor
private final class DetectorBox {
    var candidate: MeetingPromptDetector.Candidate?
    var suppression: MeetingPromptSuppression?
    var promptCount = 0
    var autoStartCount = 0
    var suppressionCount = 0
}

@available(macOS 14.0, *)
@MainActor
private func makeIsolatedDetector(
    calendarAccessGranted: @escaping () -> Bool = { false },
    calendarEventSnapshots: [MeetingPromptCalendarEventSnapshot] = [],
    refreshesCalendarEventSnapshots: Bool = true,
    meetingShortcutDisplay: @escaping () -> String = { "⌥M" }
) -> MeetingPromptDetector {
    let detector = MeetingPromptDetector(
        calendarAccessGranted: calendarAccessGranted,
        calendarEventSnapshots: calendarEventSnapshots,
        refreshesCalendarEventSnapshots: refreshesCalendarEventSnapshots,
        fetchCalendarEventSnapshots: { _, _ in [] },
        learnedBackoffDefaults: nil,
        meetingShortcutDisplay: meetingShortcutDisplay
    )
    detector.frontmostBundleIDProvider = { nil }
    detector.runningBundleIDsProvider = { [] }
    detector.browserWindowTitlesProvider = { _ in [] }
    detector.isAutoRecordEnabled = { false }
    detector.isAutoRecordAppSelected = { _ in true }
    detector.callShortcutProvider = { _ in nil }
    return detector
}

@available(macOS 14.0, *)
@MainActor
private func makeCandidate(
    id: String,
    provider: MeetingPromptProvider,
    source: MeetingPromptSource,
    reason: MeetingPromptReason? = nil,
    evidence: MeetingPromptCallEvidence = .none
) -> MeetingPromptDetector.Candidate {
    let start = Date(timeIntervalSince1970: 2_000)
    return MeetingPromptDetector.Candidate(
        id: id,
        title: "Meeting detected",
        detail: "Design review",
        provider: provider,
        reason: reason ?? MeetingPromptHeuristics.reason(for: source, hasRuntimeContext: false),
        source: source,
        startDate: start,
        endDate: start.addingTimeInterval(30 * 60),
        meetingURL: nil,
        suggestedTranscriptTitle: source == .calendarEvent ? "Design review" : nil,
        callEvidence: evidence
    )
}

@available(macOS 14.0, *)
private func makeCalendarSnapshot(
    id: String,
    provider: MeetingPromptProvider,
    startsIn: TimeInterval,
    duration: TimeInterval = 30 * 60,
    isAllDay: Bool = false,
    now: Date
) -> MeetingPromptCalendarEventSnapshot {
    let urlString: String
    switch provider {
    case .zoom: urlString = "https://zoom.us/j/123"
    case .googleMeet: urlString = "https://meet.google.com/abc-defg-hij"
    case .teams: urlString = "https://teams.microsoft.com/l/meetup-join/example"
    case .webex: urlString = "https://company.webex.com/meet/room"
    case .facetime: urlString = "https://facetime.apple.com/join/example"
    }
    return MeetingPromptCalendarEventSnapshot(
        id: id,
        title: "Design review",
        startDate: now.addingTimeInterval(startsIn),
        endDate: now.addingTimeInterval(startsIn + duration),
        isAllDay: isAllDay,
        url: URL(string: urlString)!,
        location: nil,
        notes: nil
    )
}

private func autoRecordRequest(
    enabled: Bool = true,
    evidence: MeetingPromptCallEvidence,
    provider: MeetingPromptProvider,
    reason: MeetingPromptReason = .micInput,
    microphoneGranted: Bool = true,
    systemAudioGranted: Bool = true,
    otherCaptureActive: Bool = false,
    holdsMicrophone: Bool = true,
    isFocusedFrontWindow: Bool = true,
    isMeetPreJoin: Bool = false,
    evidenceAge: TimeInterval = MeetingAutoRecordPolicy.evidenceHoldDuration,
    isPlayingCallAudio: Bool? = nil,
    borrowedProofSource: MeetingBorrowedCallProofSource = .none,
    nativeProcessHoldsMicrophone: Bool? = nil,
    autoStartBlockedThisCall: Bool = false
) -> MeetingAutoRecordPolicy.Request {
    MeetingAutoRecordPolicy.Request(
        autoRecordEnabled: enabled,
        evidence: evidence,
        provider: provider,
        reason: reason,
        microphoneGranted: microphoneGranted,
        systemAudioGranted: systemAudioGranted,
        otherCaptureActive: otherCaptureActive,
        holdsMicrophone: holdsMicrophone,
        isFocusedFrontWindow: isFocusedFrontWindow,
        isMeetPreJoin: isMeetPreJoin,
        evidenceAge: evidenceAge,
        isPlayingCallAudio: isPlayingCallAudio ?? (evidence == .nativeApp || borrowedProofSource == .nativeApp),
        borrowedProofSource: borrowedProofSource,
        nativeProcessHoldsMicrophone: nativeProcessHoldsMicrophone ?? (evidence == .nativeApp && holdsMicrophone),
        autoStartBlockedThisCall: autoStartBlockedThisCall
    )
}
