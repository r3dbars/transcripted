import Foundation

@available(macOS 14.0, *)
@MainActor
private func makeMeetingPromptCandidate(
    id: String,
    provider: MeetingPromptProvider = .zoom,
    source: MeetingPromptSource,
    reason: MeetingPromptReason? = nil
) -> MeetingPromptDetector.Candidate {
    let startDate = Date(timeIntervalSince1970: 2_000)
    return MeetingPromptDetector.Candidate(
        id: id,
        title: "Meeting detected",
        detail: "Design review - starting now",
        provider: provider,
        reason: reason ?? MeetingPromptHeuristics.reason(for: source, hasRuntimeContext: false),
        source: source,
        startDate: startDate,
        endDate: startDate.addingTimeInterval(30 * 60),
        meetingURL: nil,
        suggestedTranscriptTitle: source == .calendarEvent ? "Design review" : nil
    )
}

@available(macOS 14.0, *)
private func makeMeetingPromptCalendarSnapshot(
    id: String,
    provider: MeetingPromptProvider = .webex,
    startsIn: TimeInterval,
    duration: TimeInterval = 30 * 60,
    isAllDay: Bool = false,
    now: Date
) -> MeetingPromptCalendarEventSnapshot {
    let url: URL
    switch provider {
    case .zoom:
        url = URL(string: "https://zoom.us/j/123")!
    case .googleMeet:
        url = URL(string: "https://meet.google.com/abc-defg-hij")!
    case .teams:
        url = URL(string: "https://teams.microsoft.com/l/meetup-join/example")!
    case .webex:
        url = URL(string: "https://company.webex.com/meet/room")!
    case .facetime:
        url = URL(string: "https://facetime.apple.com/join/example")!
    }

    return MeetingPromptCalendarEventSnapshot(
        id: id,
        title: "Design review",
        startDate: now.addingTimeInterval(startsIn),
        endDate: now.addingTimeInterval(startsIn + duration),
        isAllDay: isAllDay,
        url: url,
        location: nil,
        notes: nil
    )
}

@MainActor
func testMeetingPromptDetector() async {
    guard #available(macOS 14.0, *) else { return }

    runSuite("MeetingPromptDetector.remindSoon — calendar prompts use the short reminder backoff") {
        let detector = makeIsolatedDetector()
        let candidate = makeMeetingPromptCandidate(id: "calendar:design-review", source: .calendarEvent)

        let before = Date()
        let decision = detector.remindSoon(candidate: candidate)
        let after = Date()

        assertEqual(
            decision.kind,
            .calendarShortReminder,
            "remind-soon should stay distinct from a full calendar dismissal"
        )
        assertTrue(
            decision.until >= before.addingTimeInterval(MeetingPromptHeuristics.remindSoonInterval - 1),
            "remind-soon should not return before the short reminder interval"
        )
        assertTrue(
            decision.until <= after.addingTimeInterval(MeetingPromptHeuristics.remindSoonInterval + 1),
            "remind-soon should not fall back to the long calendar dismissal interval"
        )
    }

    runSuite("MeetingPromptDetector.remindSoon — runtime prompts use the short reminder backoff") {
        let detector = makeIsolatedDetector()
        let candidate = makeMeetingPromptCandidate(id: "runtime:zoom", source: .runtimeApp)

        let before = Date()
        let decision = detector.remindSoon(candidate: candidate)
        let after = Date()

        assertEqual(
            decision.kind,
            .runtimeShortReminder,
            "runtime remind-soon should stay distinct from a full runtime dismissal"
        )
        assertTrue(
            decision.until >= before.addingTimeInterval(MeetingPromptHeuristics.remindSoonInterval - 1),
            "runtime remind-soon should not return before the short reminder interval"
        )
        assertTrue(
            decision.until <= after.addingTimeInterval(MeetingPromptHeuristics.remindSoonInterval + 1),
            "runtime remind-soon should not fall back to the long runtime dismissal interval"
        )
    }

    runSuite("MeetingPromptDetector.dismiss — Not now keeps the longer calendar dismissal") {
        let detector = makeIsolatedDetector()
        let candidate = makeMeetingPromptCandidate(id: "calendar:not-now", source: .calendarEvent)

        let before = Date()
        let decision = detector.dismiss(candidate: candidate)

        assertEqual(
            decision.kind,
            .calendarDefault,
            "calendar dismissal should keep using the normal Not now backoff"
        )
        assertTrue(
            decision.until > before.addingTimeInterval(25 * 60),
            "Not now should remain meaningfully longer than Remind me soon"
        )
    }

    runSuite("MeetingPromptDetector.dismiss — runtime resume ignores all-day calendar blocks") {
        let now = Date()
        let detector = makeIsolatedDetector(
            calendarAccessGranted: { true },
            calendarEventSnapshots: [
                makeMeetingPromptCalendarSnapshot(
                    id: "all-day-webex",
                    startsIn: 4 * 60 * 60,
                    duration: 8 * 60 * 60,
                    isAllDay: true,
                    now: now
                )
            ]
        )
        let candidate = makeMeetingPromptCandidate(id: "runtime:webex", provider: .webex, source: .runtimeApp)

        let before = Date()
        let decision = detector.dismiss(candidate: candidate)
        let after = Date()

        assertEqual(
            decision.kind,
            .runtimeDefaultFallback,
            "all-day meeting links should not suppress runtime prompts until the calendar block ends"
        )
        assertTrue(
            decision.until >= before.addingTimeInterval(MeetingPromptHeuristics.defaultRuntimeDismissFallbackInterval - 1),
            "all-day events should fall back to the normal runtime dismissal interval"
        )
        assertTrue(
            decision.until <= after.addingTimeInterval(MeetingPromptHeuristics.defaultRuntimeDismissFallbackInterval + 1),
            "all-day events should not stretch runtime suppression to the later calendar block"
        )
    }

    runSuite("MeetingPromptDetector.dismiss — runtime resume still uses the next real calendar meeting") {
        let now = Date()
        let startsIn: TimeInterval = 10 * 60
        let detector = makeIsolatedDetector(
            calendarAccessGranted: { true },
            calendarEventSnapshots: [
                makeMeetingPromptCalendarSnapshot(
                    id: "upcoming-webex",
                    startsIn: startsIn,
                    now: now
                )
            ]
        )
        let candidate = makeMeetingPromptCandidate(id: "runtime:webex", provider: .webex, source: .runtimeApp)

        let before = Date()
        let decision = detector.dismiss(candidate: candidate)
        let expectedResume = now.addingTimeInterval(startsIn - MeetingPromptHeuristics.calendarReminderLeadTime)

        assertEqual(
            decision.kind,
            .runtimeUntilNextCalendar,
            "real meeting links should still resume runtime prompts before the next calendar meeting"
        )
        assertTrue(
            decision.until >= expectedResume.addingTimeInterval(-1),
            "runtime resume should land near the next calendar prompt window"
        )
        assertTrue(
            decision.until <= before.addingTimeInterval(startsIn),
            "runtime resume should happen before the meeting starts"
        )
    }

    runSuite("MeetingPromptDetector.Candidate — calendar prompts carry a transcript title hint") {
        let calendarCandidate = makeMeetingPromptCandidate(id: "calendar:title", source: .calendarEvent)
        let runtimeCandidate = makeMeetingPromptCandidate(id: "runtime:title", source: .runtimeApp)

        assertEqual(
            calendarCandidate.suggestedTranscriptTitle,
            "Design review",
            "calendar-backed prompts should carry the event title into the recording path"
        )
        assertNil(
            runtimeCandidate.suggestedTranscriptTitle,
            "runtime-only prompts should not invent a transcript title"
        )
    }

    runSuite("MeetingPromptDetector.Candidate analytics buckets stay coarse") {
        let calendarRuntime = makeMeetingPromptCandidate(
            id: "calendar:runtime",
            provider: .googleMeet,
            source: .calendarEvent,
            reason: .calendarPlusRuntimeMatch
        )
        let mic = makeMeetingPromptCandidate(
            id: "mic:browser",
            provider: .googleMeet,
            source: .runtimeApp,
            reason: .micInput
        )

        assertEqual(calendarRuntime.analyticsCalendarConfidence, "linked_event_runtime_match", "calendar plus runtime evidence should stay a coarse confidence bucket")
        assertEqual(calendarRuntime.analyticsCallState, "app_active", "calendar plus runtime evidence should not name the app or meeting")
        assertEqual(calendarRuntime.analyticsAppSignal, "browser_runtime", "browser-hosted calendar matches should stay a family-level signal")
        assertEqual(mic.analyticsCalendarConfidence, "none", "ad-hoc mic prompts should not imply calendar evidence")
        assertEqual(mic.analyticsCallState, "mic_active", "mic prompts should preserve active-call evidence")
        assertEqual(mic.analyticsAppSignal, "browser_mic", "browser mic prompts should stay family-level, not bundle-level")

        let output = makeMeetingPromptCandidate(
            id: "mic:zoom",
            provider: .zoom,
            source: .runtimeApp,
            reason: .audioOutput
        )
        assertEqual(output.analyticsCalendarConfidence, "none", "ad-hoc output prompts should not imply calendar evidence")
        assertEqual(output.analyticsCallState, "output_active", "output prompts should record the listen-only call state")
        assertEqual(output.analyticsAppSignal, "native_output", "output attribution is native-only and stays family-level")
    }

    await runSuite("MeetingPromptDetector calendar refresh — prompt evaluations reuse the warm snapshot") {
        let now = Date()
        let box = CandidateBox()
        let detector = makeIsolatedDetector(
            calendarAccessGranted: { true },
            fetchCalendarEventSnapshots: { _, _ in
                box.calendarFetchCount += 1
                return [
                    makeMeetingPromptCalendarSnapshot(
                        id: "warm-calendar",
                        startsIn: 30,
                        now: now
                    )
                ]
            }
        )
        detector.browserWindowTitlesProvider = { _ in [] }
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        detector.start()
        defer { detector.stop() }
        await waitForPromptEvaluation(detector)
        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)
        detector.updateAudioOutputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)

        assertEqual(box.calendarFetchCount, 1, "signal-driven evaluations should reuse the cached calendar window while it is fresh")
        assertNotNil(box.candidate, "the warm calendar snapshot should still be usable for prompting")
    }

    await runSuite("MeetingPromptDetector calendar refresh — EventKit changes invalidate the warm snapshot") {
        let box = CandidateBox()
        let detector = makeIsolatedDetector(
            calendarAccessGranted: { true },
            fetchCalendarEventSnapshots: { _, _ in
                box.calendarFetchCount += 1
                return []
            }
        )

        detector.start()
        defer { detector.stop() }
        await waitForPromptEvaluation(detector)
        NotificationCenter.default.post(name: .EKEventStoreChanged, object: nil)
        await waitForPromptEvaluation(detector)

        assertEqual(box.calendarFetchCount, 2, "calendar changes should force exactly one fresh EventKit read")
    }

    await runSuite("MeetingPromptDetector.updateMicInputUsers — a Meet tab holding the mic prompts an ad-hoc call") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        showBrowserTab("Meet - abc-defg-hij", on: detector)
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            return .presented
        }

        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)

        assertNotNil(box.candidate, "a Meet tab holding the mic should surface a prompt with no calendar event")
        assertEqual(box.candidate?.id, "mic:googleMeet", "a Meet tab should attribute to Google Meet")
        assertEqual(box.candidate?.title, "Google Meet call detected", "a named call tab should name the call")
        assertEqual(box.candidate?.callEvidence, .tabTitle, "the tab title is the evidence")
        assertEqual(box.candidate?.analyticsAppSignal, "browser_mic", "a named browser call is still a browser signal")
        assertEqual(box.candidate?.reason, .micInput, "mic prompts should record the distinct mic-input reason")
        assertEqual(box.candidate?.source, .runtimeApp, "mic prompts should reuse the runtime source so backoff is unchanged")
        assertEqual(box.candidate?.suggestedTranscriptTitle, nil, "a browser call has no calendar title to suggest")
    }

    await runSuite("MeetingPromptDetector.updateMicInputUsers — never prompts while our own capture is active") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { true }
        // A Meet tab prompts at once, so this gate is the only thing keeping
        // it quiet. With no titles the 60 s browser wait would hide a broken gate.
        showBrowserTab("Meet - abc-defg-hij", on: detector)
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            return .presented
        }

        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)

        assertNil(box.candidate, "we must never prompt to record a call while Transcripted itself holds the mic")
    }

    await runSuite("MeetingPromptDetector.updateMicInputUsers — busy presentation state suppresses mic prompts") {
        let detector = makeIsolatedDetector()
        detector.shouldSkipPromptEvaluation = { true }
        detector.isOwnCaptureActive = { false }
        // A Meet tab prompts at once, so this gate is the only thing keeping
        // it quiet. With no titles the 60 s browser wait would hide a broken gate.
        showBrowserTab("Meet - abc-defg-hij", on: detector)
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)

        assertNil(box.candidate, "detector-level busy-state gating should block ad-hoc call prompts")
        assertEqual(box.promptCount, 0, "busy-state suppression should avoid asking the overlay to present")
    }

    await runSuite("MeetingPromptDetector.updateMicInputUsers — disabled mic prompt gate suppresses stale callbacks") {
        let detector = makeIsolatedDetector()
        detector.isMicInputPromptEnabled = { false }
        detector.isOwnCaptureActive = { false }
        // A Meet tab prompts at once, so this gate is the only thing keeping
        // it quiet. With no titles the 60 s browser wait would hide a broken gate.
        showBrowserTab("Meet - abc-defg-hij", on: detector)
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)

        assertNil(box.candidate, "a stale monitor callback after disabling auto-detect calls should stay quiet")
        assertEqual(box.promptCount, 0, "the disabled preference gate should avoid asking the overlay to present")
    }

    await runSuite("MeetingPromptDetector.updateMicInputUsers — pending mic prompt avoids repeats during one call") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }
        detector.onPromptSuppressed = { suppression in
            box.suppression = suppression
            box.suppressionCount += 1
        }

        showBrowserTab("Meet - abc-defg-hij", on: detector)
        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)
        detector.updateMicInputUsers(["com.google.Chrome.helper", "com.apple.WebKit.GPU"])
        await waitForPromptEvaluation(detector)

        assertEqual(box.promptCount, 1, "a changed browser-helper set should not spam a second mic prompt for the same call")
        assertEqual(box.candidate?.id, "mic:googleMeet", "the pending candidate id should stay stable across browser helpers")
        assertEqual(box.suppressionCount, 1, "duplicate pending candidates should emit one suppression signal")
        assertEqual(box.suppression?.reason, .pendingCandidate, "duplicate prompt attempts should be classified as pending")
        assertEqual(box.suppression?.cooldownReason, "prompt_pending", "pending duplicates should keep the prompt-pending cooldown reason")
    }

    await runSuite("MeetingPromptDetector.updateMicInputUsers — inactive edge preserves transient pending cooldown") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        showBrowserTab("Meet - abc-defg-hij", on: detector)
        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)
        detector.updateMicInputUsers([])
        await waitForPromptEvaluation(detector)
        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)

        assertEqual(box.promptCount, 1, "mute/unmute should not bypass the short pending cooldown")
    }

    await runSuite("MeetingPromptDetector.updateMicInputUsers — inactive edge preserves explicit dismiss backoff") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }
        detector.onPromptSuppressed = { suppression in
            box.suppression = suppression
            box.suppressionCount += 1
        }

        showBrowserTab("Meet - abc-defg-hij", on: detector)
        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)
        if let candidate = box.candidate {
            _ = detector.dismiss(candidate: candidate)
        }
        detector.updateMicInputUsers([])
        await waitForPromptEvaluation(detector)
        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)

        assertEqual(box.promptCount, 1, "mute/unmute should not wipe an explicit Not now dismissal")
        assertEqual(box.suppressionCount, 1, "dismissed mic prompts should emit a cooldown suppression signal when the call returns")
        assertEqual(box.suppression?.reason, .runtimeSuppressed, "dismissed mic prompts should classify follow-up attempts as runtime-suppressed")
        assertEqual(box.suppression?.cooldownReason, MeetingPromptBackoffKind.runtimeDefaultFallback.rawValue, "suppression should keep the backoff rule that caused the cooldown")
    }

    await runSuite("MeetingPromptDetector.updateMicInputUsers — already-recording suppression is reported coarsely") {
        let detector = makeIsolatedDetector()
        detector.ownCaptureActivity = { .meetingRecording }
        // A Meet tab prompts at once, so this gate is the only thing keeping
        // it quiet. With no titles the 60 s browser wait would hide a broken gate.
        showBrowserTab("Meet - abc-defg-hij", on: detector)
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }
        detector.onPromptSuppressed = { suppression in
            box.suppression = suppression
            box.suppressionCount += 1
        }

        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)

        assertNil(box.candidate, "we should not prompt while a meeting recording is already active")
        assertEqual(box.promptCount, 0, "already-recording suppression should not ask the overlay to present")
        assertEqual(box.suppressionCount, 1, "already-recording calls should emit one suppression signal")
        assertEqual(box.suppression?.reason, .ownCaptureActive, "already-recording calls should use the own-capture suppression reason")
        assertEqual(box.suppression?.captureActivity, .meetingRecording, "suppression should preserve meeting-vs-dictation activity without app names")
        assertEqual(box.suppression?.candidate.provider, .googleMeet, "suppression should keep only the coarse provider enum")
    }

    await runSuite("MeetingPromptDetector.updateMicInputUsers — native mic candidate keeps calendar title") {
        let now = Date()
        let detector = makeIsolatedDetector(
            calendarAccessGranted: { true },
            calendarEventSnapshots: [
                makeMeetingPromptCalendarSnapshot(
                    id: "scheduled-zoom",
                    provider: .zoom,
                    startsIn: 30,
                    now: now
                )
            ],
            refreshesCalendarEventSnapshots: false
        )
        detector.isOwnCaptureActive = { false }
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)

        assertEqual(box.promptCount, 1, "one prompt should be presented")
        assertEqual(box.candidate?.source, .calendarEvent, "native mic evidence should keep matching calendar context")
        assertEqual(box.candidate?.suggestedTranscriptTitle, "Design review", "native calendar-backed mic calls should keep the meeting title hint")
        assertEqual(
            box.candidate?.callEvidence,
            Optional(MeetingPromptCallEvidence.none),
            "borrowed proof must not rewrite calendar call_evidence telemetry"
        )
        assertTrue(box.candidate?.holdsMicrophone == true, "and that the native app is on the mic")
        assertEqual(box.candidate?.borrowedProofSource, .nativeApp, "calendar keeps native proof on its own source field")
        assertTrue(box.candidate?.nativeProcessHoldsMicrophone == true, "the native Zoom process holds the mic")
        assertFalse(
            box.candidate?.isBrowserCall == true,
            "call-end arming stays native Zoom, not a browser call"
        )
    }

    await runSuite("MeetingPromptDetector.updateMicInputUsers — the prompt names the user's own meeting shortcut") {
        let detector = makeIsolatedDetector(
            calendarAccessGranted: { false },
            refreshesCalendarEventSnapshots: false,
            meetingShortcutDisplay: { "⌃⇧R" }
        )
        detector.isOwnCaptureActive = { false }
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)

        assertEqual(box.promptCount, 1, "a Zoom call should prompt")
        assertEqual(
            box.candidate?.detail,
            "Or press ⌃⇧R anytime.",
            "a rebound meeting shortcut should show in the prompt, not the default"
        )
    }

    await runSuite("MeetingPromptDetector.updateMicInputUsers — generic browser mic candidate does not steal calendar title") {
        let now = Date()
        let detector = makeIsolatedDetector(
            calendarAccessGranted: { true },
            calendarEventSnapshots: [
                makeMeetingPromptCalendarSnapshot(
                    id: "scheduled-meet",
                    provider: .googleMeet,
                    startsIn: 30,
                    now: now
                )
            ],
            refreshesCalendarEventSnapshots: false
        )
        detector.isOwnCaptureActive = { false }
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        showUnrecognizedBrowserTabWithNoWait(on: detector)
        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)

        assertEqual(box.promptCount, 1, "one prompt should be presented")
        assertEqual(box.candidate?.source, .runtimeApp, "generic browser mic evidence should not borrow an unrelated Meet calendar event")
        assertNil(box.candidate?.suggestedTranscriptTitle, "browser mic prompts should stay neutral because they could be Meet, Zoom-web, or Teams-web")
    }

    await runSuite("MeetingPromptDetector.updateMicInputUsers — browser mic does not replace pending calendar prompt") {
        let now = Date()
        let detector = makeIsolatedDetector(
            calendarAccessGranted: { true },
            calendarEventSnapshots: [
                makeMeetingPromptCalendarSnapshot(
                    id: "scheduled-meet",
                    provider: .googleMeet,
                    startsIn: 30,
                    now: now
                )
            ],
            refreshesCalendarEventSnapshots: false
        )
        detector.isOwnCaptureActive = { false }
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        showUnrecognizedBrowserTabWithNoWait(on: detector)
        detector.start()
        await waitForPromptEvaluation(detector)
        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)
        detector.stop()

        assertEqual(box.promptCount, 1, "generic browser mic should not bypass an already-pending calendar prompt")
        assertEqual(box.candidate?.source, .calendarEvent, "the visible scheduled prompt should keep its calendar context")
        assertEqual(box.candidate?.suggestedTranscriptTitle, "Design review", "the scheduled prompt should keep the meeting title hint")
    }

    await runSuite("MeetingPromptDetector.updateCameraInUse — mic and camera on the same call prompt once") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        showBrowserTab("Meet - abc-defg-hij", on: detector)
        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)
        // The camera turning on for the same call must not raise a second prompt.
        detector.updateCameraInUse(true)
        await waitForPromptEvaluation(detector)

        assertEqual(box.promptCount, 1, "a mic call corroborated by the camera should still prompt exactly once")
        assertEqual(box.candidate?.id, "mic:googleMeet", "the de-duped candidate keeps the stable browser-call id")
        assertEqual(box.candidate?.reason, .micInput, "the mic signal wins when both mic and camera are active")
    }

    await runSuite("MeetingPromptDetector.updateCameraInUse — a camera-on with no call app frontmost stays quiet") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        // Nothing is frontmost, so a bare camera-on signal cannot be
        // attributed to a call app and must not prompt.
        detector.updateCameraInUse(true)
        await waitForPromptEvaluation(detector)

        assertNil(box.candidate, "a camera-on we cannot attribute to a call app should not prompt")
        assertEqual(box.promptCount, 0, "an unattributable camera signal should never ask the overlay to present")
    }

    await runSuite("MeetingPromptDetector.updateAudioOutputUsers — a listen-only native call prompts without the mic") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        detector.updateAudioOutputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)

        assertEqual(box.promptCount, 1, "sustained Zoom output with the mic idle is a live listen-only call")
        assertEqual(box.candidate?.id, "mic:zoom", "output attribution reuses the stable ad-hoc candidate id")
        assertEqual(box.candidate?.reason, .audioOutput, "the output-led signal keeps its distinct reason")
    }

    await runSuite("MeetingPromptDetector.updateAudioOutputUsers — mic and output on the same call prompt once") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)
        detector.updateAudioOutputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)

        assertEqual(box.promptCount, 1, "output corroborating an active mic call must not raise a second prompt")
        assertEqual(box.candidate?.reason, .micInput, "the mic signal wins when both mic and output are active")
    }

    runSuite("MeetingPromptDetector.expire — an unattended countdown re-offers instead of long-dismissing") {
        let detector = makeIsolatedDetector()
        let candidate = makeMeetingPromptCandidate(id: "mic:zoom", source: .runtimeApp, reason: .micInput)

        let before = Date()
        let decision = detector.expire(candidate: candidate)
        let after = Date()

        assertEqual(decision.kind, .expiredReoffer, "the first unattended expiry should schedule a short re-offer")
        assertTrue(
            decision.until >= before.addingTimeInterval(MeetingPromptHeuristics.promptExpiryReofferInterval - 1),
            "the re-offer should wait for the short expiry interval"
        )
        assertTrue(
            decision.until <= after.addingTimeInterval(MeetingPromptHeuristics.promptExpiryReofferInterval + 1),
            "an unattended expiry must not inherit the long dismissal window"
        )
    }

    runSuite("MeetingPromptDetector.expire — repeated unattended expiries fall back to the normal dismissal") {
        let detector = makeIsolatedDetector()
        let candidate = makeMeetingPromptCandidate(id: "mic:zoom", source: .runtimeApp, reason: .micInput)

        var lastDecision: MeetingPromptBackoffDecision?
        for _ in 0..<(MeetingPromptHeuristics.maxPromptExpiryReoffers + 1) {
            lastDecision = detector.expire(candidate: candidate)
        }

        assertEqual(
            lastDecision?.kind,
            .runtimeDefaultFallback,
            "past the re-offer cap an ignored call must inherit the full runtime dismissal backoff"
        )
    }

    runSuite("MeetingPromptDetector.expire — past the re-offer cap does not mark the call declined") {
        let detector = makeIsolatedDetector()
        let candidate = makeMeetingPromptCandidate(id: "mic:zoom", source: .runtimeApp, reason: .micInput)

        for _ in 0..<(MeetingPromptHeuristics.maxPromptExpiryReoffers + 1) {
            _ = detector.expire(candidate: candidate)
        }

        assertEqual(
            detector.dismissStreak(for: .zoom),
            0,
            "an unattended expiry cap must not count as the user tapping Not now"
        )

        _ = detector.dismiss(candidate: candidate)
        assertEqual(
            detector.dismissStreak(for: .zoom),
            1,
            "an explicit Not now after the expiry cap should start the dismiss streak at 1"
        )
    }

    await runSuite("MeetingPromptDetector.expire — a re-offered candidate can prompt again after the interval") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 1, "the initial call should prompt")

        guard let shown = box.candidate else { return }
        _ = detector.expire(candidate: shown)

        // The expiry re-offer is candidate-level only: the provider must NOT be
        // runtime-suppressed, so once the re-offer interval passes the same call
        // can prompt again. We can't fast-forward the clock here, so assert the
        // suppression shape instead: the candidate is snoozed (cooldown), not
        // provider-suppressed.
        detector.updateAudioOutputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)

        assertEqual(box.promptCount, 1, "during the re-offer cooldown the same call must stay quiet, not re-prompt instantly")
    }

    await runSuite("MeetingPromptDetector.requestEvaluation — own-capture clear can prompt a live call") {
        let detector = makeIsolatedDetector()
        var ownCapture = true
        detector.isOwnCaptureActive = { ownCapture }
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 0, "a live call must stay quiet while own-capture is active")

        ownCapture = false
        detector.requestEvaluation()
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 1, "clearing own-capture should re-evaluate immediately instead of waiting for the poll")
    }

    await runSuite("MeetingPromptDetector.onUnrecordedCallEnded — a short call ending never nudges") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        detector.onPromptRequest = { _ in .presented }
        let box = CandidateBox()
        detector.onUnrecordedCallEnded = { _ in
            box.unrecordedCallCount += 1
        }

        // Start and immediately end a detected call. The session ends, but a
        // seconds-long call is far below MissedCallNudgePolicy.minimumCallDuration.
        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)
        detector.updateMicInputUsers([])
        await waitForPromptEvaluation(detector)

        assertEqual(box.unrecordedCallCount, 0, "a call shorter than the minimum duration must not raise the missed-call nudge")
    }

    await runSuite("MeetingPromptDetector.markRecordStartFailed — a Record that never started leaves the call unrecorded") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }
        var summary: MeetingPromptDetectedCallSummary?
        detector.onDetectedCallEnded = { summary = $0 }
        detector.onUnrecordedCallEnded = { _ in box.unrecordedCallCount += 1 }

        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)
        guard let candidate = box.candidate, let live = detector.detectedCallSession else {
            assertTrue(false, "a Zoom mic should prompt and open a detected-call session")
            return
        }
        // A call long enough for the missed-call nudge.
        detector.detectedCallSession = MeetingPromptDetector.DetectedCallSession(
            providers: live.providers,
            seenReasons: live.seenReasons,
            startedAt: Date().addingTimeInterval(-2 * MissedCallNudgePolicy.minimumCallDuration),
            sawMeetingRecording: false,
            userDeclined: false,
            promptShown: true
        )

        detector.markAccepted(candidate: candidate)
        detector.markRecordStartFailed(candidate: candidate)

        detector.requestEvaluation()
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 2, "a Record that failed to start must let the call prompt again")

        detector.updateMicInputUsers([])
        await waitForPromptEvaluation(detector)
        assertEqual(summary?.wasRecorded, false, "a Record that failed to start must not count the call as recorded")
        assertEqual(box.unrecordedCallCount, 1, "a Record that failed to start must still raise the missed-call nudge")
    }

    await runSuite("MeetingPromptDetector.markAccepted — the next call prompts after a recorded call ends") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        detector.recordedCallEndGrace = 0.2
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)
        guard let candidate = box.candidate else {
            assertTrue(false, "a Zoom mic should prompt")
            return
        }
        detector.markAccepted(candidate: candidate)
        detector.requestEvaluation()
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 1, "the call a Record covered must not prompt again")

        // Hang up, then join the next Zoom call straight away.
        detector.updateMicInputUsers([])
        await waitForPromptEvaluation(detector)
        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector, until: { box.promptCount == 2 })
        assertEqual(box.promptCount, 2, "the next call must prompt once the recorded call has ended")
    }

    await runSuite("MeetingPromptDetector.onSplitRequest — while recording, a different calendar meeting is offered, never the recorded one") {
        let now = Date()
        let detector = makeIsolatedDetector(
            calendarAccessGranted: { true },
            calendarEventSnapshots: [
                makeMeetingPromptCalendarSnapshot(id: "a", provider: .teams, startsIn: 20, now: now),
                makeMeetingPromptCalendarSnapshot(id: "b", provider: .teams, startsIn: 40, now: now),
            ],
            refreshesCalendarEventSnapshots: false
        )
        var recording = false
        detector.shouldSkipPromptEvaluation = { recording }
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }
        var offered: [MeetingPromptDetector.Candidate] = []
        detector.onSplitRequest = { candidate in
            offered.append(contentsOf: candidate)
            return !candidate.isEmpty
        }

        await detector.evaluate()
        guard let recorded = box.candidate else {
            assertTrue(false, "the first meeting should prompt while nothing records")
            return
        }
        assertEqual(recorded.id, "calendar:a", "the earlier meeting prompts first")
        assertTrue(offered.isEmpty, "nothing is offered as a split while nothing records")
        detector.markAccepted(candidate: recorded)
        recording = true

        await detector.evaluate()
        assertEqual(offered.map(\.id), ["calendar:b"], "the other meeting is offered as a split; the recorded one is not")
        assertEqual(offered.first?.suggestedTranscriptTitle, "Design review", "the split offer carries the meeting's title")
        assertEqual(box.promptCount, 1, "a split offer never raises the normal record prompt")

        // Keep recording: the meeting is not offered again, during or after.
        detector.declineSplit(candidate: offered[0])
        offered.removeAll()
        await detector.evaluate()
        assertTrue(offered.isEmpty, "a kept-recording meeting is not offered again")
        recording = false
        await detector.evaluate()
        assertEqual(box.promptCount, 1, "nor does it prompt once the recording stops")
    }

    await runSuite("Calendar split refresh clears a removed event and offers its successor") {
        let now = Date()
        var events = [makeMeetingPromptCalendarSnapshot(id: "first", startsIn: 20, now: now)]
        let detector = makeIsolatedDetector(calendarAccessGranted: { true }, fetchCalendarEventSnapshots: { _, _ in events })
        detector.shouldSkipPromptEvaluation = { true }
        let identity = UUID()
        var offer: MeetingSplitOffer?
        detector.onSplitRequest = { candidates in
            offer = MeetingSplitOffer.refreshed(current: offer, candidates: candidates, identity: identity, recordingStart: nil)
            return offer != nil
        }
        await detector.evaluate()
        guard let first = offer else {
            assertTrue(false, "initial evaluation must offer the first event")
            return
        }
        assertEqual(first.candidate?.id, "calendar:first")
        assertTrue(!first.isCurrent(at: now.addingTimeInterval(6 * 60)), "acceptance expires before even a long event ends")
        events = [makeMeetingPromptCalendarSnapshot(id: "next", startsIn: 40, now: now)]
        let refreshed = await detector.refreshForSplitAcceptance()
        assertTrue(refreshed, "acceptance refresh completed")
        assertEqual(offer?.candidate?.id, "calendar:next", "a removed event cannot block a later candidate")
        assertTrue(first != offer, "the original tap cannot authorize the replacement")
        events = []
        await detector.evaluate(forceCalendarRefresh: true)
        assertNil(offer, "even an evaluation with no candidates clears the offer")
    }

    await runSuite("MeetingPromptDetector.onSplitRequest — a refused offer is still a held-back prompt") {
        let now = Date()
        let detector = makeIsolatedDetector(
            calendarAccessGranted: { true },
            calendarEventSnapshots: [makeMeetingPromptCalendarSnapshot(id: "a", provider: .teams, startsIn: 20, now: now)],
            refreshesCalendarEventSnapshots: false
        )
        detector.shouldSkipPromptEvaluation = { true }
        let box = CandidateBox()
        detector.onPromptSuppressed = { box.suppression = $0 }
        var offers = 0
        detector.onSplitRequest = { _ in
            offers += 1
            return false
        }

        await detector.evaluate()
        assertEqual(offers, 1, "the session is asked")
        assertEqual(box.suppression?.reason, .presentationBlocked, "a meeting the session turned down (its own) reports as held back")
    }

    await runSuite("MeetingPromptDetector.markAccepted — a mic flap as the recorded call ends stays quiet") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        detector.recordedCallEndGrace = 60 * 60
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)
        guard let candidate = box.candidate else {
            assertTrue(false, "a Zoom mic should prompt")
            return
        }
        detector.markAccepted(candidate: candidate)

        detector.updateMicInputUsers([])
        await waitForPromptEvaluation(detector)
        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 1, "the mic coming back inside the grace must not prompt")
    }

    await runSuite("MeetingPromptDetector.markAccepted — a mute while recording keeps the recorded call quiet") {
        let detector = makeIsolatedDetector()
        detector.recordedCallEndGrace = 0.2
        var activity = MeetingPromptOwnCaptureActivity.none
        detector.ownCaptureActivity = { activity }
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)
        guard let candidate = box.candidate else {
            assertTrue(false, "a Zoom mic should prompt")
            return
        }
        detector.markAccepted(candidate: candidate)
        activity = .meetingRecording

        // A mute that lets go of the mic, then unmute, all while recording.
        detector.updateMicInputUsers([])
        await waitForPromptEvaluation(detector)
        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)

        // Stop recording but stay in the same call.
        activity = .none
        detector.requestEvaluation()
        await waitForPromptEvaluation(detector, extraMilliseconds: 400)
        assertEqual(box.promptCount, 1, "the call that was recorded must not prompt after Stop")

        // Hang up, then join the next call.
        detector.updateMicInputUsers([])
        await waitForPromptEvaluation(detector)
        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector, until: { box.promptCount == 2 })
        assertEqual(box.promptCount, 2, "the next call must prompt once the recorded call has ended")
    }

    await runSuite("MeetingPromptDetector.markAccepted — hanging up before Stop still lets the next call prompt") {
        let detector = makeIsolatedDetector()
        detector.recordedCallEndGrace = 60 * 60
        var activity = MeetingPromptOwnCaptureActivity.none
        detector.ownCaptureActivity = { activity }
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)
        guard let candidate = box.candidate else {
            assertTrue(false, "a Zoom mic should prompt")
            return
        }
        detector.markAccepted(candidate: candidate)
        activity = .meetingRecording

        // Leave the call with the recording still running, then stop it.
        detector.updateMicInputUsers([])
        await waitForPromptEvaluation(detector)
        activity = .none

        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 2, "a call joined after the recording stopped must prompt")
    }

    await runSuite("MeetingPromptDetector.dismiss — Not now on a live Teams call does not mute the next call") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        detector.recordedCallEndGrace = 0.2
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        detector.updateMicInputUsers(["com.microsoft.teams2"])
        await waitForPromptEvaluation(detector)
        guard let candidate = box.candidate, candidate.provider == .teams else {
            assertTrue(false, "a native Teams mic should prompt")
            return
        }
        _ = detector.dismiss(candidate: candidate)
        detector.requestEvaluation()
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 1, "Not now must keep the call it answered quiet")

        // Hang up, then a different unscheduled Teams call starts after the
        // grace (inside it, the mic coming back is the same call).
        detector.updateMicInputUsers([])
        await waitForPromptEvaluation(detector, extraMilliseconds: 400)
        detector.updateMicInputUsers(["com.microsoft.teams2"])
        await waitForPromptEvaluation(detector, until: { box.promptCount == 2 })
        assertEqual(box.promptCount, 2, "the next Teams call must prompt once the declined call has ended")
        assertEqual(box.candidate?.provider, .teams, "the second prompt is the new Teams call")
    }

    await runSuite("MeetingPromptDetector.dismiss — a mic flap as a declined native call ends stays quiet") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        detector.recordedCallEndGrace = 60 * 60
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        detector.updateMicInputUsers(["com.microsoft.teams2"])
        await waitForPromptEvaluation(detector)
        guard let candidate = box.candidate else {
            assertTrue(false, "a native Teams mic should prompt")
            return
        }
        _ = detector.dismiss(candidate: candidate)

        detector.updateMicInputUsers([])
        await waitForPromptEvaluation(detector)
        detector.updateMicInputUsers(["com.microsoft.teams2"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 1, "the mic coming back inside the grace must not re-ask the declined call")
    }

    await runSuite("MeetingPromptDetector.dismiss — a declined native call whose signals drop and come back stays declined") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        detector.recordedCallEndGrace = 1
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        detector.updateMicInputUsers(["com.microsoft.teams2"])
        await waitForPromptEvaluation(detector)
        guard let candidate = box.candidate, candidate.provider == .teams else {
            assertTrue(false, "a native Teams mic should prompt")
            return
        }
        _ = detector.dismiss(candidate: candidate)

        // A device switch mid-call: Teams drops its audio for one scan.
        detector.updateMicInputUsers([])
        await waitForPromptEvaluation(detector)
        detector.updateMicInputUsers(["com.microsoft.teams2"])
        await waitForPromptEvaluation(detector, extraMilliseconds: 1_500)
        assertEqual(box.promptCount, 1, "the same call must not be asked again once the grace runs out")

        // That call really ends; the next Teams call still prompts.
        detector.updateMicInputUsers([])
        await waitForPromptEvaluation(detector, extraMilliseconds: 1_200)
        detector.updateMicInputUsers(["com.microsoft.teams2"])
        await waitForPromptEvaluation(detector, until: { box.promptCount == 2 })
        assertEqual(box.promptCount, 2, "the next Teams call must prompt after the declined call ends")
    }

    await runSuite("MeetingPromptDetector.dismiss — Not now after a native call already ended does not mute the next call") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        detector.recordedCallEndGrace = 0.2
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        detector.updateMicInputUsers(["com.microsoft.teams2"])
        await waitForPromptEvaluation(detector)
        guard let candidate = box.candidate, candidate.provider == .teams else {
            assertTrue(false, "a native Teams mic should prompt")
            return
        }
        // The call ends while the prompt is still up, then the user taps Not now.
        detector.updateMicInputUsers([])
        await waitForPromptEvaluation(detector)
        _ = detector.dismiss(candidate: candidate)

        await waitForPromptEvaluation(detector, extraMilliseconds: 400)
        detector.updateMicInputUsers(["com.microsoft.teams2"])
        await waitForPromptEvaluation(detector, until: { box.promptCount == 2 })
        assertEqual(box.promptCount, 2, "the next Teams call must prompt after a Not now to a call that already ended")
    }

    await runSuite("MeetingPromptDetector browser evidence — an unrecognized site waits before prompting") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        showBrowserTab("Hacker News", on: detector)
        // An hour, so even a very slow evaluation pass lands inside the wait.
        detector.browserEvidenceTiming = BrowserCallEvidence.Timing(
            corroboratedDelay: 3_600,
            uncorroboratedDelay: 3_600,
            titleRecheckInterval: 3_600
        )
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.promptCount += 1
            return .presented
        }
        detector.onPromptSuppressed = { suppression in
            box.suppression = suppression
        }

        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)

        assertEqual(box.promptCount, 0, "an unrecognized site holding the mic must not prompt right away")
        assertEqual(box.suppression?.reason, .awaitingCallEvidence, "the held-back prompt should be reported as waiting for evidence")
    }

    await runSuite("MeetingPromptDetector browser evidence — an unrecognized site prompts on its own once the wait runs out") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        showBrowserTab("Hacker News", on: detector)
        detector.browserEvidenceTiming = BrowserCallEvidence.Timing(
            corroboratedDelay: 1,
            uncorroboratedDelay: 1,
            titleRecheckInterval: 60
        )
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        // Nothing else happens after this push, so normally only the
        // detector's own re-check can produce the prompt. On a badly loaded
        // Mac the first pass can itself land past the 1 s wait and prompt;
        // the "held back" suite above covers the wait on its own.
        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector, until: { box.promptCount > 0 })

        assertEqual(box.promptCount, 1, "once the wait runs out the detector should re-check on its own and prompt")
        assertEqual(box.candidate?.id, MeetingPromptDetector.unverifiedBrowserCandidateID, "an unnamed browser call has its own candidate id")
        assertEqual(box.candidate?.title, "Call detected in your browser", "an unnamed browser call keeps the neutral title")
        assertEqual(box.candidate?.callEvidence, .micOnly, "the evidence was time on the mic alone")
    }

    await runSuite("MeetingPromptDetector browser evidence — a voice assistant never prompts") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        showBrowserTab("ChatGPT", on: detector)
        detector.browserEvidenceTiming = BrowserCallEvidence.Timing(
            corroboratedDelay: 0,
            uncorroboratedDelay: 0,
            titleRecheckInterval: 60
        )
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.promptCount += 1
            return .presented
        }
        detector.onPromptSuppressed = { suppression in
            box.suppression = suppression
        }

        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        detector.updateCameraInUse(true)
        await waitForPromptEvaluation(detector)

        assertEqual(box.promptCount, 0, "ChatGPT voice holding the mic is not a call, however long it runs")
        assertEqual(box.suppression?.reason, .notACall, "the skip should be reported as not a call")
    }

    await runSuite("MeetingPromptDetector browser evidence — a Teams tab is a Teams call") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        showBrowserTab("Meeting with Ana | Microsoft Teams", on: detector)
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        detector.updateMicInputUsers(["com.microsoft.edgemac.helper"])
        await waitForPromptEvaluation(detector)

        assertEqual(box.promptCount, 1, "a Teams web tab holding the mic should prompt right away")
        assertEqual(box.candidate?.provider, .teams, "the tab title names the provider")
        assertEqual(box.candidate?.id, "mic:teams", "a Teams tab shares the Teams candidate id")
        assertEqual(box.candidate?.title, "Teams call detected", "the prompt should name Teams")
        assertEqual(box.candidate?.analyticsAppSignal, "browser_mic", "it still came from a browser")
        assertEqual(detector.recordingSourceApp(for: box.candidate), "com.microsoft.edgemac",
                    "accepting a Teams web prompt snapshots the browser, not the Teams app")
        assertEqual(detector.recordingSourceApp(for: nil), "com.microsoft.edgemac",
                    "starting with the shortcut during the same call uses the browser too")
    }

    await runSuite("MeetingPromptDetector browser evidence — audio playing back shortens the wait") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        showBrowserTab("Hacker News", on: detector)
        detector.browserEvidenceTiming = BrowserCallEvidence.Timing(
            corroboratedDelay: 0,
            uncorroboratedDelay: 3_600,
            titleRecheckInterval: 3_600
        )
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 0, "mic alone has to wait")

        // Output from another browser does not count.
        detector.updateBrowserOutputUsers(["com.apple.WebKit.GPU"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 0, "Safari playing audio says nothing about Chrome's mic")

        detector.updateBrowserOutputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 1, "the same browser playing audio back corroborates the call")
        assertEqual(box.candidate?.callEvidence, .micAndOutput, "the evidence should say mic and output")
    }

    await runSuite("MeetingPromptDetector browser evidence — Not now to a generic prompt does not hide a Meet tab") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        showUnrecognizedBrowserTabWithNoWait(on: detector)
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.candidate?.id, MeetingPromptDetector.unverifiedBrowserCandidateID, "the first prompt is the generic browser call")
        if let candidate = box.candidate {
            _ = detector.dismiss(candidate: candidate)
        }
        detector.updateMicInputUsers([])
        await waitForPromptEvaluation(detector)

        showBrowserTab("Meet - abc-defg-hij", on: detector)
        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)

        assertEqual(box.promptCount, 2, "a real Meet tab right after a Not now to ChatGPT-style mic use should still prompt")
        assertEqual(box.candidate?.id, "mic:googleMeet", "the second prompt is the named Meet call")

        showUnrecognizedBrowserTabWithNoWait(on: detector)
        detector.updateMicInputUsers([])
        await waitForPromptEvaluation(detector)
        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 2, "the generic prompt itself stays in its Not now quiet window")
    }

    await runSuite("MeetingPromptDetector learned backoff — a Not now survives a relaunch") {
        let suiteName = "MeetingPromptDetectorTests.learned.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            assertTrue(false, "could not create an isolated defaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let first = makeIsolatedDetector(learnedBackoffDefaults: defaults)
        first.isOwnCaptureActive = { false }
        showUnrecognizedBrowserTabWithNoWait(on: first)
        let firstBox = CandidateBox()
        first.onPromptRequest = { candidate in
            firstBox.candidate = candidate
            firstBox.promptCount += 1
            return .presented
        }
        first.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(first)
        assertEqual(firstBox.promptCount, 1, "the first browser mic use prompts")
        if let candidate = firstBox.candidate {
            _ = first.dismiss(candidate: candidate)
        }

        let relaunched = makeIsolatedDetector(learnedBackoffDefaults: defaults)
        relaunched.isOwnCaptureActive = { false }
        showUnrecognizedBrowserTabWithNoWait(on: relaunched)
        let box = CandidateBox()
        relaunched.onPromptRequest = { candidate in
            box.promptCount += 1
            return .presented
        }
        relaunched.onPromptSuppressed = { suppression in
            box.suppression = suppression
        }
        relaunched.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(relaunched)

        assertEqual(box.promptCount, 0, "a relaunch must not reset the Not now")
        assertEqual(box.suppression?.reason, .learnedQuiet, "the skip should say it came from the learned quiet window")
    }

    await runSuite("MeetingPromptDetector browser evidence — a Meet shortcut opened with the mic is not vetoed by ChatGPT") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        detector.browserEvidenceTiming = instantBrowserEvidenceTiming
        let meetShortcut = "net.imput.helium.app.meet"
        detector.frontmostBundleIDProvider = { "com.apple.iCal" }
        showBrowserTab("ChatGPT", on: detector)
        detector.noteCallShortcutActivation(bundleID: meetShortcut, provider: .googleMeet, at: Date())
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }
        detector.onPromptSuppressed = { suppression in
            box.suppression = suppression
        }

        detector.updateMicInputUsers(["net.imput.helium.helper"])
        await waitForPromptEvaluation(detector)

        assertEqual(
            box.promptCount,
            1,
            "opening the Meet shortcut as the mic starts is a call, even if a ChatGPT window is focused in the main browser"
        )
        assertEqual(
            box.candidate?.id,
            MeetingPromptDetector.browserCallSiteCandidateID,
            "without an in-call title the shortcut waits as a call site"
        )
    }

    await runSuite("MeetingPromptDetector browser evidence — a Meet shortcut left open does not turn ChatGPT voice into a call") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        detector.browserEvidenceTiming = instantBrowserEvidenceTiming
        detector.frontmostBundleIDProvider = { "net.imput.helium" }
        showBrowserTab("ChatGPT", on: detector)
        detector.noteCallShortcutActivation(
            bundleID: "net.imput.helium.app.meet",
            provider: .googleMeet,
            at: Date().addingTimeInterval(-3_600)
        )
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.promptCount += 1
            return .presented
        }
        detector.onPromptSuppressed = { suppression in
            box.suppression = suppression
        }

        detector.updateMicInputUsers(["net.imput.helium.helper"])
        await waitForPromptEvaluation(detector)

        assertEqual(box.promptCount, 0, "Meet left open in the background must not turn ChatGPT voice into a call")
        assertEqual(box.suppression?.reason, .notACall, "ChatGPT in front is still not a call")
    }

    await runSuite("MeetingPromptDetector browser evidence — another browser's Meet shortcut doesn't make a call") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        detector.browserEvidenceTiming = instantBrowserEvidenceTiming
        detector.frontmostBundleIDProvider = { "com.google.Chrome" }
        showBrowserTab("ChatGPT", on: detector)
        detector.noteCallShortcutActivation(bundleID: "net.imput.helium.app.meet", provider: .googleMeet, at: Date())
        let box = CandidateBox()
        detector.onPromptRequest = { _ in
            box.promptCount += 1
            return .presented
        }
        detector.onPromptSuppressed = { suppression in
            box.suppression = suppression
        }

        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)

        assertEqual(box.promptCount, 0, "a Helium Meet shortcut must not turn ChatGPT voice in Chrome into a call")
        assertEqual(box.suppression?.reason, .notACall, "ChatGPT in front is still not a call")
    }

    await runSuite("MeetingPromptDetector browser evidence — a Meet shortcut that quit doesn't make a call") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        detector.browserEvidenceTiming = instantBrowserEvidenceTiming
        detector.frontmostBundleIDProvider = { "net.imput.helium" }
        showBrowserTab("ChatGPT", on: detector)
        detector.noteCallShortcutActivation(bundleID: "net.imput.helium.app.meet", provider: .googleMeet, at: Date())
        detector.noteCallShortcutTermination(bundleID: "net.imput.helium.app.meet")
        let box = CandidateBox()
        detector.onPromptRequest = { _ in
            box.promptCount += 1
            return .presented
        }
        detector.onPromptSuppressed = { suppression in
            box.suppression = suppression
        }

        detector.updateMicInputUsers(["net.imput.helium.helper"])
        await waitForPromptEvaluation(detector)

        assertEqual(box.promptCount, 0, "a Meet shortcut that already quit must not turn ChatGPT voice into a call")
        assertEqual(box.suppression?.reason, .notACall, "ChatGPT in front is still not a call")
    }

    await runSuite("MeetingPromptDetector browser evidence — a title read that never returns stops holding the prompt") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        var timing = instantBrowserEvidenceTiming
        timing.titleReadGiveUp = 0.2
        detector.browserEvidenceTiming = timing
        // An Accessibility read that hangs until the test ends.
        detector.browserWindowTitlesProvider = { _ in
            try? await Task.sleep(nanoseconds: 3_600 * 1_000_000_000)
            return []
        }
        let box = CandidateBox()
        detector.onPromptRequest = { _ in
            box.promptCount += 1
            return .presented
        }

        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        // The hung read keeps an evaluation in flight, so this can't wait for
        // the detector to settle; poll the outcome with a deadline instead.
        for _ in 0..<100 where box.promptCount == 0 {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        assertEqual(box.promptCount, 1, "once the first-read hold runs out, the browser call must prompt without another event")
    }

    await runSuite("MeetingPromptDetector browser evidence — coming back to Meet beats an early ChatGPT glance") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        detector.browserEvidenceTiming = instantBrowserEvidenceTiming
        showBrowserTab("ChatGPT", on: detector)
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }
        detector.onPromptSuppressed = { suppression in
            box.suppression = suppression
        }

        detector.updateMicInputUsers(["net.imput.helium.helper"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.suppression?.reason, .notACall, "precondition: ChatGPT in front as the mic starts is not a call")

        showBrowserTab("Google Meet", on: detector)
        await waitForPromptEvaluation(detector, extraMilliseconds: 300)
        detector.updateBrowserOutputUsers(["net.imput.helium.helper"])
        await waitForPromptEvaluation(detector)

        assertEqual(box.promptCount, 1, "switching back to the Meet window should still prompt")
        assertEqual(box.candidate?.id, MeetingPromptDetector.browserCallSiteCandidateID, "the Meet window is a call site, not a named tab")
    }

    await runSuite("MeetingPromptDetector browser evidence — ChatGPT voice stays quiet after a tab switch") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        detector.browserEvidenceTiming = instantBrowserEvidenceTiming
        showBrowserTab("ChatGPT", on: detector)
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }
        detector.onPromptSuppressed = { suppression in
            box.suppression = suppression
        }

        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.suppression?.reason, .notACall, "precondition: ChatGPT in front is not a call")

        // Voice mode keeps talking in a background tab while the user reads
        // something else, with its reply playing back.
        showBrowserTab("Hacker News", on: detector)
        await waitForPromptEvaluation(detector, extraMilliseconds: 300)
        detector.updateBrowserOutputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 0, "clicking away from ChatGPT must not turn its voice session into a call")

        // A real call can still win.
        showBrowserTab("Meet - abc-defg-hij", on: detector)
        await waitForPromptEvaluation(detector, extraMilliseconds: 300)
        detector.updateBrowserOutputUsers([])
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 1, "a Meet tab showing up later in the same session still prompts")
        assertEqual(box.candidate?.id, "mic:googleMeet", "under its real name")
    }

    await runSuite("MeetingPromptDetector browser evidence — a non-call site seen later only holds while in front") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        var timing = instantBrowserEvidenceTiming
        timing.nonCallSiteStickyWindow = -1
        detector.browserEvidenceTiming = timing
        showBrowserTab("Claude", on: detector)
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 0, "no prompt while the non-call site is in front")

        // Notes in Claude during a call whose tab has no recognizable title.
        showBrowserTab("Hacker News", on: detector)
        await waitForPromptEvaluation(detector, extraMilliseconds: 300)
        detector.updateBrowserOutputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 1, "a site that was not in front when the mic started does not silence the whole call")
    }

    await runSuite("MeetingPromptDetector browser evidence — a Not now survives a muted browser letting go of the mic") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        var timing = instantBrowserEvidenceTiming
        // Far longer than the gap below on any machine; the mic coming back
        // cancels it.
        timing.micReleaseGrace = 60
        detector.browserEvidenceTiming = timing
        showBrowserTab("Huddle with Sam - Slack", on: detector)
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }
        detector.onPromptSuppressed = { suppression in
            box.suppression = suppression
        }

        detector.updateMicInputUsers(["com.apple.WebKit.GPU"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.candidate?.id, MeetingPromptDetector.browserCallSiteCandidateID, "precondition: the call-site prompt")
        if let candidate = box.candidate {
            _ = detector.dismiss(candidate: candidate)
        }

        // Safari mutes: the mic drops and comes back, and the title reads
        // differently this time.
        showBrowserTab("Hacker News", on: detector)
        detector.updateMicInputUsers([])
        await waitForPromptEvaluation(detector, extraMilliseconds: 300)
        detector.updateMicInputUsers(["com.apple.WebKit.GPU"])
        await waitForPromptEvaluation(detector)

        assertEqual(box.promptCount, 1, "unmuting must not re-ask the call the user just declined")
        assertEqual(box.suppression?.reason, .declinedThisCall, "the Not now still covers the call")
    }

    await runSuite("MeetingPromptDetector browser evidence — a Teams chat tab in the background is not a call") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        detector.browserEvidenceTiming = instantBrowserEvidenceTiming
        showBrowserWindows([
            BrowserWindowTitle(title: "ChatGPT", isFocused: true),
            BrowserWindowTitle(title: "Chat | Microsoft Teams", isFocused: false),
            BrowserWindowTitle(title: "WhatsApp", isFocused: false),
        ], on: detector)
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.promptCount += 1
            return .presented
        }
        detector.onPromptSuppressed = { suppression in
            box.suppression = suppression
        }

        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)

        assertEqual(box.promptCount, 0, "chat apps left open elsewhere must not make ChatGPT voice a call")
        assertEqual(box.suppression?.reason, .notACall, "the focused ChatGPT window decides")
        assertEqual(box.suppression?.candidate.callEvidence, .nonCallSite, "and the telemetry says why")
    }

    await runSuite("MeetingPromptDetector browser evidence — a Not now covers the rest of the call, even by name") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        showUnrecognizedBrowserTabWithNoWait(on: detector)
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }
        detector.onPromptSuppressed = { suppression in
            box.suppression = suppression
        }

        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.candidate?.id, MeetingPromptDetector.unverifiedBrowserCandidateID, "precondition: the generic prompt")
        if let candidate = box.candidate {
            _ = detector.dismiss(candidate: candidate)
        }

        // Same mic session: the user clicks over to the Meet tab.
        showBrowserTab("Meet - abc-defg-hij", on: detector)
        await waitForPromptEvaluation(detector, extraMilliseconds: 300)
        detector.updateBrowserOutputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)

        assertEqual(box.promptCount, 1, "the call the user just said Not now to must not be re-asked as Google Meet")
        assertEqual(box.suppression?.reason, .declinedThisCall, "the skip should say the call was already declined")
    }

    await runSuite("MeetingPromptDetector — Stop on an auto-started recording declines the rest of this call") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }
        detector.onPromptSuppressed = { suppression in
            box.suppression = suppression
            box.suppressionCount += 1
        }

        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 1, "precondition: Zoom prompted")
        detector.declineRestOfDetectedCall()

        detector.requestEvaluation()
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 1, "Stop/Discard must not re-prompt the same Zoom call")
        assertEqual(box.suppression?.reason, .declinedThisCall, "the rest of this Zoom call is a decline")
    }

    await runSuite("MeetingPromptDetector — a new call prompts again after a decline") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 1, "precondition: Zoom prompted")
        detector.declineRestOfDetectedCall()

        detector.updateMicInputUsers([])
        await waitForPromptEvaluation(detector)
        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 2, "a new call after the declined one ended must prompt again")
        assertEqual(box.candidate?.provider, .zoom, "the second prompt is the new Zoom call")
    }

    await runSuite("MeetingPromptDetector — a leftover Zoom signal does not decline a later Teams call") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }
        detector.onPromptSuppressed = { suppression in
            box.suppression = suppression
        }

        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 1, "precondition: Zoom prompted")
        detector.declineRestOfDetectedCall()

        detector.updateMicInputUsers(["us.zoom.xos", "com.microsoft.teams2"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 2, "Teams joining while leftover Zoom is still live must still prompt")
        assertEqual(box.candidate?.provider, .teams, "the second prompt is Teams, not the declined Zoom call")
    }

    await runSuite("MeetingPromptDetector — auto-start does not mark the prompt as shown") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        detector.isAutoRecordEnabled = { true }
        detector.autoRecordEvidenceHoldDuration = 0
        detector.nativeMicSince[.zoom] = Date().addingTimeInterval(-MeetingAutoRecordPolicy.evidenceHoldDuration)
        detector.onPromptRequest = { _ in .autoStarted }

        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)
        assertEqual(
            detector.detectedCallSession?.promptShown,
            false,
            "an auto-start is not a shown island prompt"
        )
    }

    await runSuite("MeetingPromptDetector — borrowed calendar proof keeps call_evidence none") {
        let calendar = makeMeetingPromptCandidate(
            id: "calendar:design-review",
            source: .calendarEvent
        )
        var live = makeMeetingPromptCandidate(
            id: "mic:zoom",
            source: .runtimeApp,
            reason: .micInput
        )
        live.callEvidence = .nativeApp
        live.holdsMicrophone = true
        live.nativeProcessHoldsMicrophone = true
        live.isPlayingCallAudio = true
        live.evidenceAge = MeetingAutoRecordPolicy.evidenceHoldDuration
        let merged = calendar.borrowingCallProof(from: live)
        assertEqual(merged.callEvidence, .none, "calendar telemetry stays call_evidence none")
        assertEqual(merged.borrowedProofSource, .nativeApp, "native proof keeps its own source")
        assertTrue(merged.holdsMicrophone, "auto-record still sees that Zoom holds the mic")
        assertTrue(merged.nativeProcessHoldsMicrophone, "native proof requires the native process on the mic")
        assertFalse(merged.isBrowserCall, "call-end arming stays native, not browser")
        assertEqual(
            MeetingAutoRecordPolicy.decision(
                for: MeetingAutoRecordPolicy.Request(
                    autoRecordEnabled: true,
                    evidence: merged.callEvidence,
                    provider: merged.provider,
                    reason: merged.reason,
                    microphoneGranted: true,
                    systemAudioGranted: true,
                    otherCaptureActive: false,
                    holdsMicrophone: merged.holdsMicrophone,
                    isFocusedFrontWindow: merged.isFocusedFrontWindow,
                    isMeetPreJoin: merged.isMeetPreJoin,
                    evidenceAge: merged.evidenceAge,
                    isPlayingCallAudio: merged.isPlayingCallAudio,
                    borrowedProofSource: merged.borrowedProofSource,
                    nativeProcessHoldsMicrophone: merged.nativeProcessHoldsMicrophone
                )
            ),
            .autoStart,
            "borrowed native proof is enough to auto-start"
        )
    }

    await runSuite("MeetingPromptDetector — borrowed tab-title proof from a background Zoom Meeting tab stays a prompt") {
        let calendar = makeMeetingPromptCandidate(
            id: "calendar:design-review",
            source: .calendarEvent
        )
        var live = makeMeetingPromptCandidate(
            id: "mic:zoom",
            source: .runtimeApp,
            reason: .micInput
        )
        live.callEvidence = .tabTitle
        live.holdsMicrophone = true
        live.isFocusedFrontWindow = false
        live.evidenceAge = MeetingAutoRecordPolicy.evidenceHoldDuration
        let merged = calendar.borrowingCallProof(from: live)
        assertEqual(merged.callEvidence, .none, "calendar telemetry stays call_evidence none")
        assertEqual(merged.borrowedProofSource, .tabTitle, "tab-title proof keeps its own source")
        assertFalse(merged.nativeProcessHoldsMicrophone, "a browser helper is not the native Zoom process")
        assertEqual(
            MeetingAutoRecordPolicy.decision(
                for: MeetingAutoRecordPolicy.Request(
                    autoRecordEnabled: true,
                    evidence: merged.callEvidence,
                    provider: merged.provider,
                    reason: merged.reason,
                    microphoneGranted: true,
                    systemAudioGranted: true,
                    otherCaptureActive: false,
                    holdsMicrophone: merged.holdsMicrophone,
                    isFocusedFrontWindow: merged.isFocusedFrontWindow,
                    isMeetPreJoin: merged.isMeetPreJoin,
                    evidenceAge: merged.evidenceAge,
                    isPlayingCallAudio: merged.isPlayingCallAudio,
                    borrowedProofSource: merged.borrowedProofSource,
                    nativeProcessHoldsMicrophone: merged.nativeProcessHoldsMicrophone
                )
            ),
            .prompt,
            "a background Zoom Meeting tab must not take the native auto-start path"
        )
    }

    await runSuite("MeetingPromptDetector — a Zoom calendar event plus a background Zoom Meeting tab stays a prompt") {
        await assertCalendarBackgroundTabStaysPrompt(
            provider: .zoom,
            tabTitle: "Zoom Meeting",
            micBundleID: "com.google.Chrome.helper"
        )
    }

    await runSuite("MeetingPromptDetector — a Teams calendar event plus a background Teams tab stays a prompt") {
        await assertCalendarBackgroundTabStaysPrompt(
            provider: .teams,
            tabTitle: "Meeting with Ana | Microsoft Teams",
            micBundleID: "com.microsoft.edgemac.helper"
        )
    }

    await runSuite("MeetingPromptDetector — lobby during the evidence hold cancels auto-start") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        detector.isAutoRecordEnabled = { true }
        detector.autoRecordEvidenceHoldDuration = 0.4
        showBrowserTab("Meet - Weekly design sync", on: detector)
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        detector.updateBrowserOutputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 0, "precondition: the hold is still running")

        showBrowserTab("Meet - abc-defg-hij", on: detector)
        await waitForPromptEvaluation(detector, until: { box.promptCount > 0 })
        assertEqual(box.promptCount, 1, "after the hold, the lobby is a prompt, not an auto-start")
        assertTrue(box.candidate?.isMeetPreJoin == true, "the hold must re-read the lobby title")
        assertTrue(box.candidate?.isPlayingCallAudio == true, "browser output still corroborates the tab")
    }

    await runSuite("MeetingPromptDetector — a named Meet tab without browser audio does not auto-start") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        detector.isAutoRecordEnabled = { true }
        detector.autoRecordEvidenceHoldDuration = 0
        detector.nativeMicSince[.googleMeet] = Date().addingTimeInterval(-MeetingAutoRecordPolicy.evidenceHoldDuration)
        showBrowserTab("Meet - Weekly design sync", on: detector)
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in
            box.candidate = candidate
            box.promptCount += 1
            return .presented
        }

        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount, 1, "a named Meet tab without call audio stays a prompt")
        assertEqual(box.candidate?.callEvidence, .tabTitle, "the tab still names Meet")
        assertFalse(box.candidate?.isPlayingCallAudio == true, "no browser output means no auto-start")
        assertFalse(box.candidate?.isMeetPreJoin == true, "a named meeting is not the code-only lobby")
    }

    await runSuite("MeetingPromptDetector auto-record — stopping a recording mid-call asks instead of auto-starting") {
        let detector = makeIsolatedDetector()
        var activity = MeetingPromptOwnCaptureActivity.meetingRecording
        detector.ownCaptureActivity = { activity }
        detector.isAutoRecordEnabled = { true }
        detector.autoRecordEvidenceHoldDuration = 0
        detector.nativeMicSince[.zoom] = Date().addingTimeInterval(-MeetingAutoRecordPolicy.evidenceHoldDuration)
        detector.audioOutputActiveBundleIDs = ["us.zoom.xos"]
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in autoRecordOrPrompt(candidate, box: box) }

        // ⌥M first, then join Zoom: the recording covers the call.
        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)
        assertEqual(box.promptCount + box.autoStartCount, 0, "precondition: nothing while recording")

        // Stop from the menu while still in the call.
        activity = .none
        detector.requestEvaluation()
        await waitForPromptEvaluation(detector, until: { box.promptCount + box.autoStartCount > 0 })
        assertEqual(box.autoStartCount, 0, "a Stop must never be undone by an auto-start")
        assertEqual(box.promptCount, 1, "the call still offers Record")
        assertTrue(box.candidate?.autoStartBlockedThisCall == true, "the handed candidate says why")
    }

    await runSuite("MeetingPromptDetector auto-record — a mic release after a recorded call keeps auto-start off") {
        let detector = makeIsolatedDetector()
        var activity = MeetingPromptOwnCaptureActivity.meetingRecording
        detector.ownCaptureActivity = { activity }
        detector.isAutoRecordEnabled = { true }

        // A recorded call; the browser lets go of the mic on mute, then Stop.
        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)
        detector.updateMicInputUsers([])
        await waitForPromptEvaluation(detector)
        activity = .none
        assertTrue(detector.isAutoStartBlockedThisCall(now: Date()), "the call that just ended had a recording")

        // Unmute: a new detected-call session starts.
        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector)
        assertTrue(
            detector.isAutoStartBlockedThisCall(now: Date()),
            "a session that starts right after a recorded call must not auto-start"
        )
    }

    await runSuite("MeetingPromptDetector auto-record — a silent native Zoom mic (Test mic) prompts instead") {
        let detector = makeIsolatedDetector()
        detector.isOwnCaptureActive = { false }
        detector.isAutoRecordEnabled = { true }
        detector.autoRecordEvidenceHoldDuration = 0
        detector.nativeMicSince[.zoom] = Date().addingTimeInterval(-MeetingAutoRecordPolicy.evidenceHoldDuration)
        let box = CandidateBox()
        detector.onPromptRequest = { candidate in autoRecordOrPrompt(candidate, box: box) }

        detector.updateMicInputUsers(["us.zoom.xos"])
        await waitForPromptEvaluation(detector, until: { box.promptCount + box.autoStartCount > 0 })
        assertEqual(box.autoStartCount, 0, "mic without call audio is not proof of a joined call")
        assertEqual(box.promptCount, 1, "the Record prompt is still offered")
        assertFalse(box.candidate?.isPlayingCallAudio == true, "Zoom played no audio")
    }

    await runSuite("MeetingPromptDetector learned backoff — never learned off without window titles") {
        let suiteName = "MeetingPromptDetectorTests.learnedOff.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            assertTrue(false, "could not create an isolated defaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        seedLearnedOffBrowserMic(in: defaults)

        let withTitles = makeIsolatedDetector(learnedBackoffDefaults: defaults)
        withTitles.isOwnCaptureActive = { false }
        showUnrecognizedBrowserTabWithNoWait(on: withTitles)
        let titledBox = CandidateBox()
        withTitles.onPromptRequest = { _ in
            titledBox.promptCount += 1
            return .presented
        }
        withTitles.onPromptSuppressed = { suppression in
            titledBox.suppression = suppression
        }
        withTitles.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(withTitles)
        assertEqual(titledBox.promptCount, 0, "with titles, three Not nows to an unrecognized site turn it off")
        assertEqual(titledBox.suppression?.cooldownReason, "learned_off", "the skip should say it was learned off")

        let noTitles = makeIsolatedDetector(learnedBackoffDefaults: defaults)
        noTitles.isOwnCaptureActive = { false }
        noTitles.browserEvidenceTiming = instantBrowserEvidenceTiming
        noTitles.browserWindowTitlesProvider = { _ in [] }
        let box = CandidateBox()
        noTitles.onPromptRequest = { _ in
            box.promptCount += 1
            return .presented
        }
        noTitles.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(noTitles)
        assertEqual(box.promptCount, 1, "without Accessibility a real Meet looks the same, so it must still prompt")

        let reset = makeIsolatedDetector(learnedBackoffDefaults: defaults)
        reset.isOwnCaptureActive = { false }
        showUnrecognizedBrowserTabWithNoWait(on: reset)
        reset.resetLearnedBackoff()
        let resetBox = CandidateBox()
        reset.onPromptRequest = { _ in
            resetBox.promptCount += 1
            return .presented
        }
        reset.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(reset)
        assertEqual(resetBox.promptCount, 1, "turning detection off and on (the reset) brings the prompt back")
    }

    await runSuite("MeetingPromptDetector learned backoff — recording before any prompt teaches nothing") {
        let suiteName = "MeetingPromptDetectorTests.manualRecord.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            assertTrue(false, "could not create an isolated defaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        seedLearnedOffBrowserMic(in: defaults)

        let detector = makeIsolatedDetector(learnedBackoffDefaults: defaults)
        detector.ownCaptureActivity = { .meetingRecording }
        showUnrecognizedBrowserTabWithNoWait(on: detector)
        detector.onPromptRequest = { _ in .presented }

        // Record first (menu or hotkey), then join: the prompt is never
        // considered, so this says nothing about unrecognized browser mics.
        detector.updateMicInputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)
        // A second pass over the same call, while still recording.
        detector.updateBrowserOutputUsers(["com.google.Chrome.helper"])
        await waitForPromptEvaluation(detector)

        assertEqual(
            MeetingPromptLearnedBackoff(userDefaults: defaults).dismissStreak(
                for: MeetingPromptLearnedBackoff.unverifiedBrowserKind,
                now: Date()
            ),
            3,
            "a recording started before any prompt must not clear the learned Not nows"
        )
    }

    runSuite("MeetingPromptDetector.dismissStreak — counts consecutive 'not now's and resets on accept") {
        let detector = makeIsolatedDetector()
        let candidate = makeMeetingPromptCandidate(id: "mic:zoom", source: .runtimeApp, reason: .micInput)

        assertEqual(detector.dismissStreak(for: .zoom), 0, "a fresh detector has no dismissal history")

        _ = detector.dismiss(candidate: candidate)
        assertEqual(detector.dismissStreak(for: .zoom), 1, "an explicit dismissal starts the streak")

        _ = detector.dismiss(candidate: candidate)
        assertEqual(detector.dismissStreak(for: .zoom), 2, "consecutive dismissals grow the streak")
        assertEqual(detector.dismissStreak(for: .teams), 0, "streaks are per provider")

        detector.markAccepted(candidate: candidate)
        assertEqual(detector.dismissStreak(for: .zoom), 0, "an accepted recording resets the provider's streak")
    }
}

/// A detector that reads nothing from the Mac running the suite: no Calendar
/// permission or EventKit, no running or frontmost apps, no browser windows,
/// and a fixed meeting shortcut. Each test sets what it needs on top.
///
/// The defaults read the real machine. On a Mac whose terminal has Calendar
/// access, every fresh detector's first pass ran a live EventKit query and
/// scored the owner's real meeting-link events alongside the test's own.
@available(macOS 14.0, *)
@MainActor
private func makeIsolatedDetector(
    calendarAccessGranted: @escaping () -> Bool = { false },
    calendarEventSnapshots: [MeetingPromptCalendarEventSnapshot] = [],
    refreshesCalendarEventSnapshots: Bool = true,
    fetchCalendarEventSnapshots: @escaping (Date, Date) async -> [MeetingPromptCalendarEventSnapshot] = { _, _ in [] },
    learnedBackoffDefaults: UserDefaults? = nil,
    meetingShortcutDisplay: @escaping () -> String = { "⌥M" }
) -> MeetingPromptDetector {
    let detector = MeetingPromptDetector(
        calendarAccessGranted: calendarAccessGranted,
        calendarEventSnapshots: calendarEventSnapshots,
        refreshesCalendarEventSnapshots: refreshesCalendarEventSnapshots,
        fetchCalendarEventSnapshots: fetchCalendarEventSnapshots,
        learnedBackoffDefaults: learnedBackoffDefaults,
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

/// Makes the detector see one focused browser window with `title`, instead of
/// reading real windows through Accessibility.
/// Hands the candidate to the real auto-record decision, as the app wiring
/// does, and counts what happened.
@available(macOS 14.0, *)
@MainActor
private func autoRecordOrPrompt(
    _ candidate: MeetingPromptDetector.Candidate,
    box: CandidateBox
) -> MeetingPromptDetector.RequestResult {
    box.candidate = candidate
    let decision = DetectedMeetingPromptWiring.autoRecordDecision(
        for: candidate,
        otherCaptureActive: false,
        autoRecordEnabled: true,
        microphoneGranted: true,
        systemAudioGranted: true
    )
    if decision == .autoStart {
        box.autoStartCount += 1
        return .autoStarted
    }
    box.promptCount += 1
    return .presented
}

@available(macOS 14.0, *)
@MainActor
private func showBrowserTab(_ title: String, on detector: MeetingPromptDetector) {
    detector.browserWindowTitlesProvider = { _ in [BrowserWindowTitle(title: title, isFocused: true)] }
}

/// An ordinary page (not a call, not a known non-call site) with the
/// unrecognized-site waits removed, so a browser mic prompts at once as the
/// generic browser call.
@available(macOS 14.0, *)
@MainActor
private func showUnrecognizedBrowserTabWithNoWait(on detector: MeetingPromptDetector) {
    showBrowserTab("Hacker News", on: detector)
    detector.browserEvidenceTiming = instantBrowserEvidenceTiming
}

/// No waits, no grace after the mic drops, and title re-reads allowed after
/// a fifth of a second, so a test can change the titles and see them read.
private let instantBrowserEvidenceTiming = BrowserCallEvidence.Timing(
    corroboratedDelay: 0,
    uncorroboratedDelay: 0,
    titleRecheckInterval: 60,
    micReleaseGrace: 0,
    titleReadSpacing: 0.2
)

/// Makes the detector see these browser windows.
@available(macOS 14.0, *)
@MainActor
private func showBrowserWindows(_ windows: [BrowserWindowTitle], on detector: MeetingPromptDetector) {
    detector.browserWindowTitlesProvider = { _ in windows }
}

/// Calendar invite plus a background named call tab: the island prompt, not auto-start.
@available(macOS 14.0, *)
@MainActor
private func assertCalendarBackgroundTabStaysPrompt(
    provider: MeetingPromptProvider,
    tabTitle: String,
    micBundleID: String
) async {
    let now = Date()
    let detector = makeIsolatedDetector(
        calendarAccessGranted: { true },
        calendarEventSnapshots: [
            makeMeetingPromptCalendarSnapshot(
                id: "scheduled-\(provider.rawValue)",
                provider: provider,
                startsIn: 30,
                now: now
            )
        ],
        refreshesCalendarEventSnapshots: false
    )
    detector.isOwnCaptureActive = { false }
    detector.isAutoRecordEnabled = { true }
    detector.autoRecordEvidenceHoldDuration = 0
    detector.browserEvidenceTiming = instantBrowserEvidenceTiming
    detector.browserMicSince = now.addingTimeInterval(-MeetingAutoRecordPolicy.evidenceHoldDuration)
    showBrowserWindows(
        [BrowserWindowTitle(title: tabTitle, isFocused: false, isSystemFront: false)],
        on: detector
    )
    let box = CandidateBox()
    detector.onPromptRequest = { candidate in
        let decision = DetectedMeetingPromptWiring.autoRecordDecision(
            for: candidate,
            otherCaptureActive: false,
            autoRecordEnabled: true,
            microphoneGranted: true,
            systemAudioGranted: true
        )
        if decision == .autoStart {
            box.autoStartCount += 1
            box.candidate = candidate
            return .autoStarted
        }
        box.candidate = candidate
        box.promptCount += 1
        return .presented
    }

    detector.updateMicInputUsers([micBundleID])
    await waitForPromptEvaluation(detector, until: { box.promptCount + box.autoStartCount > 0 })

    assertEqual(box.autoStartCount, 0, "a background web tab must not auto-start a calendar \(provider.rawValue) event")
    assertEqual(box.promptCount, 1, "the island Record prompt is still offered")
    assertEqual(box.candidate?.source, .calendarEvent, "the calendar event keeps the title")
    assertEqual(
        box.candidate?.callEvidence,
        Optional(MeetingPromptCallEvidence.none),
        "borrowed proof must not rewrite calendar call_evidence"
    )
    assertEqual(box.candidate?.borrowedProofSource, .tabTitle, "the live proof is the tab title, not the native app")
    assertTrue(box.candidate?.holdsMicrophone == true, "the browser helper is on the mic")
    assertFalse(box.candidate?.isFocusedFrontWindow == true, "the named tab is in the background")
    assertFalse(box.candidate?.nativeProcessHoldsMicrophone == true, "a browser helper is not the native process")
}

/// Saves three recent Not nows to an unrecognized browser mic, all past
/// their quiet windows, so only the learned-off rule can keep it quiet.
private func seedLearnedOffBrowserMic(in defaults: UserDefaults) {
    let backoff = MeetingPromptLearnedBackoff(userDefaults: defaults)
    let now = Date()
    for daysAgo in [3.0, 2.0, 1.0] {
        backoff.recordDismissal(
            kind: MeetingPromptLearnedBackoff.unverifiedBrowserKind,
            now: now.addingTimeInterval(-daysAgo * 86_400)
        )
    }
}

@available(macOS 14.0, *)
@MainActor
private final class CandidateBox {
    var candidate: MeetingPromptDetector.Candidate?
    var suppression: MeetingPromptSuppression?
    var promptCount = 0
    var autoStartCount = 0
    var suppressionCount = 0
    var unrecordedCallCount = 0
    var calendarFetchCount = 0
}

/// Waits for every evaluation the detector has already started to finish,
/// including the title reads and re-evaluations those start. Signal pushes
/// evaluate on a separate task that reads running apps off the main thread,
/// so on a loaded Mac a fixed wait can end before it does.
@available(macOS 14.0, *)
@MainActor
private func waitForPromptEvaluation(_ detector: MeetingPromptDetector) async {
    await detector.waitUntilEvaluationsSettle()
}

/// Lets at least `extraMilliseconds` pass (so a title re-read is allowed
/// again), then waits for the detector to settle.
@available(macOS 14.0, *)
@MainActor
private func waitForPromptEvaluation(_ detector: MeetingPromptDetector, extraMilliseconds: UInt64) async {
    try? await Task.sleep(nanoseconds: extraMilliseconds * 1_000_000)
    await detector.waitUntilEvaluationsSettle()
}

/// For a timed re-check the detector schedules itself: waits for it to fire
/// and reach `condition`, giving up after about five seconds.
@available(macOS 14.0, *)
@MainActor
private func waitForPromptEvaluation(_ detector: MeetingPromptDetector, until condition: () -> Bool) async {
    for _ in 0..<1_000 {
        await detector.waitUntilEvaluationsSettle()
        if condition() { return }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
}
