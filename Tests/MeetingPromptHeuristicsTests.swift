// MeetingPromptHeuristicsTests.swift
// Tests for native-app meeting reminder heuristics and snooze policy.

import Foundation

func testMeetingPromptHeuristics() {
    runSuite("MeetingPromptHeuristics.runtimePresentation — frontmost apps get the stronger reminder") {
        let now = Date(timeIntervalSince1970: 1_000)
        let prompt = MeetingPromptHeuristics.runtimePresentation(
            providerName: "Zoom",
            isFrontmost: true,
            lastActiveAt: nil,
            now: now,
            meetingShortcut: "⌥M"
        )

        assertEqual(prompt?.title, "Zoom is open", "frontmost reminder title should be direct")
        assertEqual(prompt?.score, 4, "frontmost apps should outrank stale native reminders")
    }

    runSuite("MeetingPromptHeuristics — prompt copy names the shortcut it is given") {
        let now = Date(timeIntervalSince1970: 1_000)
        let runtime = MeetingPromptHeuristics.runtimePresentation(
            providerName: "Zoom",
            isFrontmost: true,
            lastActiveAt: nil,
            now: now,
            meetingShortcut: "⌃⇧R"
        )
        assertEqual(
            runtime?.detail,
            "Or press ⌃⇧R anytime.",
            "a rebound shortcut should replace the default in the app reminder"
        )
        let mic = MeetingPromptHeuristics.micInputPresentation(title: "Zoom call detected", meetingShortcut: "⌃⇧R")
        assertEqual(mic.detail, "Or press ⌃⇧R anytime.", "a rebound shortcut should replace the default in the call prompt")
    }

    runSuite("MeetingPromptHeuristics.runtimePresentation — recent app launches still get a reminder") {
        let now = Date(timeIntervalSince1970: 1_000)
        let prompt = MeetingPromptHeuristics.runtimePresentation(
            providerName: "Teams",
            isFrontmost: false,
            lastActiveAt: now.addingTimeInterval(-30),
            now: now,
            meetingShortcut: "⌥M"
        )

        assertEqual(prompt?.title, "Teams is open", "recent launches get the same plain reminder")
        assertEqual(prompt?.score, 3, "recent launches should score below a frontmost active app")
    }

    runSuite("MeetingPromptHeuristics.runtimePresentation — stale native activity expires") {
        let now = Date(timeIntervalSince1970: 1_000)
        let prompt = MeetingPromptHeuristics.runtimePresentation(
            providerName: "FaceTime",
            isFrontmost: false,
            lastActiveAt: now.addingTimeInterval(-(MeetingPromptHeuristics.runtimeActivityFreshness + 1)),
            now: now,
            meetingShortcut: "⌥M"
        )

        assertNil(prompt, "stale app activity should not keep prompting forever")
    }

    runSuite("MeetingPromptHeuristics.runtimePresentation — ignores future last-active timestamps") {
        let now = Date(timeIntervalSince1970: 1_000)
        let prompt = MeetingPromptHeuristics.runtimePresentation(
            providerName: "Zoom",
            isFrontmost: false,
            lastActiveAt: now.addingTimeInterval(10),
            now: now,
            meetingShortcut: "⌥M"
        )

        assertNil(prompt, "clock-skewed future activity should not create a prompt")
    }

    runSuite("MeetingPromptProvider.supportsRuntimeOnlyPrompt — app-open-only prompts require strong evidence") {
        assertFalse(
            MeetingPromptProvider.teams.supportsRuntimeOnlyPrompt,
            "Teams should not prompt just because the app is open"
        )
        assertFalse(
            MeetingPromptProvider.zoom.supportsRuntimeOnlyPrompt,
            "Zoom should not prompt just because the app is open or frontmost"
        )
        assertTrue(
            MeetingPromptProvider.webex.supportsRuntimeOnlyPrompt,
            "Webex should keep the native runtime-only prompt path"
        )
    }

    runSuite("MeetingPromptProvider.provider(forMeetingHost:) accepts exact provider hosts and subdomains") {
        assertEqual(
            MeetingPromptProvider.provider(forMeetingHost: "zoom.us"),
            .zoom,
            "Zoom's root host should be recognized"
        )
        assertEqual(
            MeetingPromptProvider.provider(forMeetingHost: "us02web.zoom.us"),
            .zoom,
            "Zoom subdomains should be recognized"
        )
        assertEqual(
            MeetingPromptProvider.provider(forMeetingHost: "meet.google.com"),
            .googleMeet,
            "Google Meet's canonical host should be recognized"
        )
        assertEqual(
            MeetingPromptProvider.provider(forMeetingHost: "company.webex.com."),
            .webex,
            "Provider subdomains with a trailing dot should be recognized"
        )
    }

    runSuite("MeetingPromptProvider.provider(forMeetingHost:) rejects lookalike domains") {
        assertNil(
            MeetingPromptProvider.provider(forMeetingHost: "zoom.us.evil.example"),
            "Zoom lookalike hosts should not trigger a meeting prompt"
        )
        assertNil(
            MeetingPromptProvider.provider(forMeetingHost: "evilzoom.us"),
            "Hosts that only contain a provider suffix should not match"
        )
        assertNil(
            MeetingPromptProvider.provider(forMeetingHost: "teams.microsoft.com.example.net"),
            "Teams lookalike hosts should not trigger a meeting prompt"
        )
        assertNil(
            MeetingPromptProvider.provider(forMeetingHost: "webex.com.attacker.test"),
            "Webex lookalike hosts should not trigger a meeting prompt"
        )
    }

    runSuite("MeetingPromptHeuristics.snoozeInterval — runtime reminders use a short follow-up interval") {
        let interval = MeetingPromptHeuristics.snoozeInterval(
            for: .runtimeApp,
            explicit: nil,
            defaultInterval: 30 * 60
        )

        assertEqual(
            interval,
            MeetingPromptHeuristics.runtimeReminderSnoozeInterval,
            "runtime reminders should reappear sooner than calendar prompts"
        )
    }

    runSuite("MeetingPromptHeuristics.snoozeInterval — calendar prompts keep the longer default") {
        let interval = MeetingPromptHeuristics.snoozeInterval(
            for: .calendarEvent,
            explicit: nil,
            defaultInterval: 30 * 60
        )

        assertEqual(interval, 30 * 60, "calendar prompts should preserve the longer snooze")
    }

    runSuite("MeetingPromptHeuristics.snoozeInterval — explicit operator interval wins") {
        let runtime = MeetingPromptHeuristics.snoozeInterval(
            for: .runtimeApp,
            explicit: 5 * 60,
            defaultInterval: 30 * 60
        )
        let calendar = MeetingPromptHeuristics.snoozeInterval(
            for: .calendarEvent,
            explicit: 10 * 60,
            defaultInterval: 30 * 60
        )

        assertEqual(runtime, 5 * 60, "runtime prompts should honor an explicit reminder interval")
        assertEqual(calendar, 10 * 60, "calendar prompts should honor an explicit reminder interval")
    }

    runSuite("MeetingPromptHeuristics.remindSoonBackoffKind — short reminders stay distinct from dismissal") {
        assertEqual(
            MeetingPromptHeuristics.remindSoonInterval,
            2 * 60,
            "remind-soon prompts should come back quickly"
        )
        assertEqual(
            MeetingPromptHeuristics.remindSoonBackoffKind(for: .calendarEvent),
            .calendarShortReminder,
            "calendar remind-soon should not look like a full dismissal"
        )
        assertEqual(
            MeetingPromptHeuristics.remindSoonBackoffKind(for: .runtimeApp),
            .runtimeShortReminder,
            "runtime remind-soon should not look like a full dismissal"
        )
    }

    runSuite("MeetingPromptHeuristics.backoffKind — keeps runtime resume and Teams dismissal buckets distinct") {
        assertEqual(
            MeetingPromptHeuristics.backoffKind(for: .zoom, source: .calendarEvent),
            .calendarDefault,
            "normal calendar dismissals should use the calendar default bucket"
        )
        assertEqual(
            MeetingPromptHeuristics.backoffKind(for: .teams, source: .calendarEvent),
            .calendarTeamsExtended,
            "Teams calendar dismissals should use the extended bucket"
        )
        assertEqual(
            MeetingPromptHeuristics.backoffKind(for: .zoom, source: .runtimeApp, hasResumeDate: true),
            .runtimeUntilNextCalendar,
            "runtime prompts with a known next calendar window should be grouped separately"
        )
        assertEqual(
            MeetingPromptHeuristics.backoffKind(for: .teams, source: .runtimeApp),
            .runtimeTeamsExtended,
            "Teams runtime dismissals should stay sticky"
        )
    }

    runSuite("MeetingPromptHeuristics.dismissMinimumInterval — Teams get a stickier dismissal") {
        let defaultInterval: TimeInterval = 30 * 60
        assertEqual(
            MeetingPromptHeuristics.dismissMinimumInterval(for: .zoom, default: defaultInterval),
            defaultInterval,
            "Zoom should keep the default dismissal interval"
        )
        assertEqual(
            MeetingPromptHeuristics.dismissMinimumInterval(for: .teams, default: defaultInterval),
            MeetingPromptHeuristics.teamsDismissMinimumInterval,
            "Teams should stay quiet longer after a dismissal"
        )
        assertEqual(
            MeetingPromptHeuristics.dismissMinimumInterval(
                for: .zoom,
                default: MeetingPromptHeuristics.defaultRuntimeDismissFallbackInterval
            ),
            MeetingPromptHeuristics.defaultRuntimeDismissFallbackInterval,
            "Zoom should keep the standard runtime fallback"
        )
        assertEqual(
            MeetingPromptHeuristics.dismissMinimumInterval(
                for: .teams,
                default: MeetingPromptHeuristics.defaultRuntimeDismissFallbackInterval
            ),
            MeetingPromptHeuristics.teamsDismissMinimumInterval,
            "Teams should fall back to the longer dismissal interval"
        )
    }

    runSuite("MeetingPromptHeuristics.reason — calendar prompts distinguish runtime-backed prompts") {
        assertEqual(
            MeetingPromptHeuristics.reason(for: .calendarEvent, hasRuntimeContext: false),
            .calendarNearby,
            "calendar-only prompts should record the nearby-calendar reason"
        )
        assertEqual(
            MeetingPromptHeuristics.reason(for: .calendarEvent, hasRuntimeContext: true),
            .calendarPlusRuntimeMatch,
            "calendar prompts with app evidence should record the combined reason"
        )
        assertEqual(
            MeetingPromptHeuristics.reason(for: .runtimeApp, hasRuntimeContext: false),
            .runtimeOnly,
            "runtime prompts should keep the runtime-only reason"
        )
    }

    runSuite("MeetingPromptWindowPolicy.shouldOfferCalendarPrompt — only prompts in the one-minute lead window") {
        assertFalse(
            MeetingPromptWindowPolicy.shouldOfferCalendarPrompt(
                startsIn: MeetingPromptHeuristics.calendarReminderLeadTime + 1,
                endsIn: 30 * 60
            ),
            "calendar prompts should not fire earlier than one minute before the meeting"
        )
        assertTrue(
            MeetingPromptWindowPolicy.shouldOfferCalendarPrompt(
                startsIn: MeetingPromptHeuristics.calendarReminderLeadTime,
                endsIn: 30 * 60
            ),
            "calendar prompts should fire at one minute before the meeting"
        )
    }

    runSuite("MeetingPromptWindowPolicy.shouldOfferCalendarPrompt — keeps a short grace period after start") {
        assertTrue(
            MeetingPromptWindowPolicy.shouldOfferCalendarPrompt(
                startsIn: -MeetingPromptHeuristics.calendarReminderPostStartGrace,
                endsIn: 25 * 60
            ),
            "calendar prompts should still be eligible during the short after-start grace period"
        )
        assertFalse(
            MeetingPromptWindowPolicy.shouldOfferCalendarPrompt(
                startsIn: -(MeetingPromptHeuristics.calendarReminderPostStartGrace + 1),
                endsIn: 25 * 60
            ),
            "calendar prompts should expire after the post-start grace period"
        )
    }

    runSuite("MeetingPromptWindowPolicy.shouldOfferCalendarPrompt — rejects ended calendar events") {
        assertFalse(
            MeetingPromptWindowPolicy.shouldOfferCalendarPrompt(
                startsIn: -3 * 60,
                endsIn: -30
            ),
            "calendar prompts should not fire after a Zoom calendar event has already ended"
        )
        assertFalse(
            MeetingPromptWindowPolicy.shouldOfferCalendarPrompt(
                startsIn: -3 * 60,
                endsIn: 0
            ),
            "calendar prompts should stop at the event end boundary"
        )
        assertTrue(
            MeetingPromptWindowPolicy.shouldOfferCalendarPrompt(
                startsIn: -3 * 60,
                endsIn: 20 * 60
            ),
            "in-progress calendar-backed meetings should still be eligible during the post-start grace period"
        )
    }

    runSuite("MeetingPromptProvider.isBrowserBundleID — matches browser families by prefix, including helpers") {
        assertTrue(
            MeetingPromptProvider.isBrowserBundleID("com.google.Chrome"),
            "the main Chrome bundle should be recognized"
        )
        assertTrue(
            MeetingPromptProvider.isBrowserBundleID("com.google.Chrome.helper"),
            "Chrome's helper process (the one that actually holds the mic in a call) must be recognized"
        )
        assertTrue(
            MeetingPromptProvider.isBrowserBundleID("com.apple.WebKit.GPU"),
            "Safari/WKWebView audio runs in a WebKit service process and must be recognized"
        )
        assertTrue(
            MeetingPromptProvider.isBrowserBundleID("com.apple.Safari"),
            "the main Safari bundle should be recognized"
        )
        assertFalse(
            MeetingPromptProvider.isBrowserBundleID("com.apple.QuickTimePlayerX"),
            "non-browser apps should not be treated as a browser call"
        )
        assertFalse(
            MeetingPromptProvider.isBrowserBundleID("com.google.ChromeEvil"),
            "a bundle id that only shares a prefix segment should not match the family"
        )
    }

    runSuite("MeetingPromptProvider — Helium is a Chromium-family browser call") {
        assertTrue(
            MeetingPromptProvider.isBrowserBundleID("net.imput.helium"),
            "the main Helium bundle should be recognized as a browser"
        )
        assertTrue(
            MeetingPromptProvider.isBrowserBundleID("net.imput.helium.helper"),
            "Helium's helper (the process that holds the mic) must be recognized"
        )
        assertTrue(
            MeetingPromptProvider.isBrowserBundleID("net.imput.helium.helper.renderer"),
            "Helium's renderer helper must be recognized so playback lines up with the mic"
        )
        assertTrue(
            MeetingPromptProvider.isBrowserBundleID("net.imput.helium.app.shortcut"),
            "a Helium web-app shortcut shares the Helium family and must be recognized"
        )
        assertFalse(
            MeetingPromptProvider.isBrowserBundleID("net.imput.heliumEvil"),
            "a bundle id that only shares a prefix segment should not match Helium"
        )
        assertEqual(
            MeetingPromptProvider.micInputProvider(forBundleID: "net.imput.helium.helper"),
            .googleMeet,
            "Helium holding the mic maps to the representative browser-call provider"
        )
        assertEqual(
            MeetingPromptProvider.cameraCallProvider(forFrontmostBundleID: "net.imput.helium"),
            .googleMeet,
            "Helium frontmost with the camera on maps to the generic browser call"
        )
        assertNil(
            MeetingPromptProvider.audioOutputProvider(forBundleID: "net.imput.helium.helper"),
            "Helium output alone is browser playback and must not prompt by itself"
        )
        assertEqual(
            MeetingPromptProvider.browserFamily(forBundleID: "net.imput.helium.helper.renderer"),
            "net.imput.helium",
            "a Helium helper belongs to the Helium family so mic and playback line up"
        )
    }

    runSuite("MeetingPromptCalendarScoring — a Teams invite with no join link is still a Teams meeting") {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        func event(location: String?) -> MeetingPromptCalendarEventSnapshot {
            MeetingPromptCalendarEventSnapshot(
                id: "weekly-sync",
                title: "Weekly Sync",
                startDate: now,
                endDate: now.addingTimeInterval(60 * 60),
                isAllDay: false,
                url: nil,
                location: location,
                notes: "Agenda to follow\n"
            )
        }
        func scored(_ event: MeetingPromptCalendarEventSnapshot) -> MeetingPromptScoredCandidate? {
            MeetingPromptCalendarScoring.calendarCandidates(
                from: [event],
                now: now,
                runtimeSnapshot: MeetingPromptRuntimeSnapshot(
                    runningBundleIDs: [],
                    frontmostBundleID: nil,
                    recentNativeActivity: [:],
                    runtimeSuppressedUntil: [:]
                )
            ).first
        }

        for location in ["Réunion Microsoft Teams", "Microsoft Teams Meeting"] {
            let candidate = scored(event(location: location))?.candidate
            assertEqual(candidate?.provider, .teams, "\(location) names Teams without a link")
            assertEqual(candidate?.source, .calendarEvent, "it is a calendar candidate, so it can offer a split")
            assertEqual(candidate?.suggestedTranscriptTitle, "Weekly Sync", "it keeps the invite title")
            assertTrue(candidate?.meetingURL == nil, "there is no link to carry")
        }
        assertTrue(scored(event(location: "Microsoft Teams Training Room")) == nil, "physical training rooms must not prompt")
        assertTrue(scored(event(location: "Room 4.12")) == nil, "a room with no link is not a call")
        assertTrue(scored(event(location: nil)) == nil, "no link and no location is not a call")
    }

    runSuite("MeetingPromptCalendarScoring — a frontmost Helium window is the meeting tab on a calendar prompt") {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let meet = MeetingPromptCalendarEventSnapshot(
            id: "design-review",
            title: "Design review",
            startDate: now,
            endDate: now.addingTimeInterval(30 * 60),
            isAllDay: false,
            url: URL(string: "https://meet.google.com/abc-defg-hij"),
            location: nil,
            notes: nil
        )

        func scored(frontmost: String?, event: MeetingPromptCalendarEventSnapshot = meet) -> MeetingPromptScoredCandidate? {
            MeetingPromptCalendarScoring.calendarCandidates(
                from: [event],
                now: now,
                runtimeSnapshot: MeetingPromptRuntimeSnapshot(
                    runningBundleIDs: [],
                    frontmostBundleID: frontmost,
                    recentNativeActivity: [:],
                    runtimeSuppressedUntil: [:]
                )
            ).first
        }

        let helium = scored(frontmost: "net.imput.helium")
        assertEqual(
            helium?.candidate.detail,
            "Design review - meeting tab is active",
            "Helium in front of a calendar Meet should say the meeting tab is active"
        )
        assertEqual(
            helium?.candidate.reason,
            .calendarPlusRuntimeMatch,
            "a frontmost browser upgrades the calendar prompt's reason"
        )
        assertEqual(helium?.score, 5, "the meeting-tab boost plus the start window should outrank a plain calendar prompt")

        assertEqual(
            scored(frontmost: "net.imput.helium.app.shortcut")?.candidate.detail,
            "Design review - meeting tab is active",
            "a Helium web-app shortcut is still the meeting tab"
        )
        assertEqual(
            scored(frontmost: "com.google.Chrome")?.candidate.reason,
            .calendarPlusRuntimeMatch,
            "Chrome still counts as the meeting tab"
        )
        for webApp in ["com.google.Chrome.app.slackwebapp", "com.apple.Safari.WebApp.gmail", "com.google.Chrome.helper"] {
            assertTrue(
                scored(frontmost: webApp)?.candidate.reason != .calendarPlusRuntimeMatch,
                "a Chrome or Safari web app or a browser helper in front is not the meeting tab"
            )
        }
        assertEqual(
            scored(frontmost: "com.google.Chrome.canary")?.candidate.reason,
            .calendarPlusRuntimeMatch,
            "Chrome Canary still counts through the Chrome family prefix"
        )

        let unrelated = scored(frontmost: "com.apple.TextEdit")
        assertEqual(
            unrelated?.candidate.detail,
            "Design review - starting now",
            "an unrelated front app should not be called a meeting tab"
        )
        assertEqual(unrelated?.candidate.reason, .calendarNearby, "no browser in front keeps the plain calendar reason")
        assertEqual(unrelated?.score, 3, "without the meeting-tab boost the start window alone scores 3")

        let zoom = MeetingPromptCalendarEventSnapshot(
            id: "zoom-review",
            title: "Design review",
            startDate: now,
            endDate: now.addingTimeInterval(30 * 60),
            isAllDay: false,
            url: URL(string: "https://zoom.us/j/123456789"),
            location: nil,
            notes: nil
        )
        assertEqual(
            scored(frontmost: "net.imput.helium", event: zoom)?.candidate.detail,
            "Design review - starting now",
            "Helium in front does not decorate a native Zoom calendar event"
        )
    }

    runSuite("MeetingPromptProvider.micInputProvider — attributes mic-holding processes to a provider") {
        assertEqual(
            MeetingPromptProvider.micInputProvider(forBundleID: "us.zoom.xos"),
            .zoom,
            "the native Zoom bundle holding the mic should attribute to Zoom"
        )
        assertEqual(
            MeetingPromptProvider.micInputProvider(forBundleID: "us.zoom.xos.helper"),
            .zoom,
            "a native conferencing helper process should still attribute to its parent app"
        )
        assertEqual(
            MeetingPromptProvider.micInputProvider(forBundleID: "com.microsoft.teams2"),
            .teams,
            "the native Teams bundle holding the mic should attribute to Teams"
        )
        assertEqual(
            MeetingPromptProvider.micInputProvider(forBundleID: "com.google.Chrome.helper"),
            .googleMeet,
            "a browser holding the mic maps to the representative browser-call provider — this closes the Meet gap"
        )
        assertEqual(
            MeetingPromptProvider.micInputProvider(forBundleID: "com.apple.WebKit.GPU"),
            .googleMeet,
            "a Safari/WebKit service holding the mic maps to the browser-call provider"
        )
        assertNil(
            MeetingPromptProvider.micInputProvider(forBundleID: "com.apple.QuickTimePlayerX"),
            "an unrecognized mic user (QuickTime, Voice Memos, …) should produce no provider and no prompt"
        )
        assertNil(
            MeetingPromptProvider.micInputProvider(forBundleID: "com.justinbetker.draft"),
            "our own bundle is not a conferencing app or browser, so attribution alone yields nil"
        )
    }

    runSuite("MeetingPromptHeuristics.micInputPresentation — mic-in-use outranks a frontmost browser") {
        let presentation = MeetingPromptHeuristics.micInputPresentation(title: "Zoom call detected", meetingShortcut: "⌥M")
        assertEqual(presentation.title, "Zoom call detected", "mic-input title should pass through unchanged")
        assertEqual(presentation.score, 5, "mic-in-use should score above the frontmost-browser runtime score of 4")
        assertTrue(
            presentation.score > MeetingPromptHeuristics.runtimePresentation(
                providerName: "Zoom",
                isFrontmost: true,
                lastActiveAt: nil,
                now: Date(timeIntervalSince1970: 1_000),
                meetingShortcut: "⌥M"
            )!.score,
            "a mic-in-use candidate should outrank a frontmost-app candidate"
        )
    }

    runSuite("MeetingPromptProvider.cameraCallProvider — attributes a camera-on signal via the frontmost call app") {
        assertEqual(
            MeetingPromptProvider.cameraCallProvider(forFrontmostBundleID: "com.google.Chrome"),
            .googleMeet,
            "a frontmost browser with the camera on maps to the generic browser call"
        )
        assertEqual(
            MeetingPromptProvider.cameraCallProvider(forFrontmostBundleID: "us.zoom.xos"),
            .zoom,
            "a frontmost native conferencing app maps to its own provider"
        )
        assertNil(
            MeetingPromptProvider.cameraCallProvider(forFrontmostBundleID: "com.apple.FaceTime"),
            "FaceTime turns the camera on just for being open, so the camera alone is not a FaceTime call"
        )
        assertNil(
            MeetingPromptProvider.cameraCallProvider(forFrontmostBundleID: "com.apple.PhotoBooth"),
            "the camera on while Photo Booth is frontmost is a selfie, not a call — no provider, no prompt"
        )
        assertNil(
            MeetingPromptProvider.cameraCallProvider(forFrontmostBundleID: nil),
            "the camera on with no frontmost app cannot be attributed, so it stays quiet"
        )
    }

    runSuite("MeetingPromptReason.isAdHocCallSignal — mic, camera, and speaker are ad-hoc signals; calendar/runtime are not") {
        assertTrue(MeetingPromptReason.micInput.isAdHocCallSignal, "mic input is an ad-hoc call signal")
        assertTrue(MeetingPromptReason.cameraInput.isAdHocCallSignal, "camera input is an ad-hoc call signal")
        assertTrue(MeetingPromptReason.audioOutput.isAdHocCallSignal, "native-app audio output is an ad-hoc call signal")
        assertFalse(MeetingPromptReason.runtimeOnly.isAdHocCallSignal, "runtime-app is not an ad-hoc mic/camera signal")
        assertFalse(MeetingPromptReason.calendarNearby.isAdHocCallSignal, "calendar is not an ad-hoc mic/camera signal")
    }

    runSuite("MeetingPromptProvider.audioOutputProvider — output attributes to native conferencing apps only") {
        assertEqual(
            MeetingPromptProvider.audioOutputProvider(forBundleID: "us.zoom.xos"),
            .zoom,
            "Zoom playing audio output maps to the Zoom provider"
        )
        assertEqual(
            MeetingPromptProvider.audioOutputProvider(forBundleID: "us.zoom.xos.helper"),
            .zoom,
            "conferencing helper processes attribute to the parent app by family prefix"
        )
        assertEqual(
            MeetingPromptProvider.audioOutputProvider(forBundleID: "com.microsoft.teams2"),
            .teams,
            "Teams playing audio output maps to the Teams provider"
        )
        assertNil(
            MeetingPromptProvider.audioOutputProvider(forBundleID: "com.google.Chrome.helper"),
            "browser output is dominated by non-call playback and must never count as a call signal"
        )
        assertNil(
            MeetingPromptProvider.audioOutputProvider(forBundleID: "com.spotify.client"),
            "media apps playing audio must never count as a call signal"
        )
    }

    runSuite("MeetingPromptHeuristics.shouldReofferAfterExpiry — unattended prompts re-offer a bounded number of times") {
        assertTrue(
            MeetingPromptHeuristics.shouldReofferAfterExpiry(expiryCount: 1),
            "the first unattended expiry should schedule a short re-offer, not a dismissal"
        )
        assertTrue(
            MeetingPromptHeuristics.shouldReofferAfterExpiry(expiryCount: MeetingPromptHeuristics.maxPromptExpiryReoffers),
            "expiries up to the cap should still re-offer"
        )
        assertFalse(
            MeetingPromptHeuristics.shouldReofferAfterExpiry(expiryCount: MeetingPromptHeuristics.maxPromptExpiryReoffers + 1),
            "past the cap an ignored call must fall back to the normal dismissal backoff"
        )
        assertTrue(
            MeetingPromptHeuristics.promptExpiryReofferInterval < MeetingPromptHeuristics.defaultRuntimeDismissFallbackInterval,
            "the re-offer interval must be meaningfully shorter than a dismissal, or the expiry path is pointless"
        )
    }

    runSuite("MeetingPromptHeuristics.promptTimeoutSeconds — live calls get their own lifetime, calendar prompts the caller's default") {
        assertEqual(
            MeetingPromptHeuristics.promptTimeoutSeconds(for: .micInput, calendarDefault: 30),
            MeetingPromptHeuristics.adHocCallPromptTimeoutSeconds,
            "an ad-hoc mic call prompt should use the live-call lifetime"
        )
        assertEqual(
            MeetingPromptHeuristics.promptTimeoutSeconds(for: .audioOutput, calendarDefault: 30),
            MeetingPromptHeuristics.adHocCallPromptTimeoutSeconds,
            "an output-led call prompt should use the live-call lifetime"
        )
        assertEqual(
            MeetingPromptHeuristics.promptTimeoutSeconds(for: .calendarNearby, calendarDefault: 30),
            30,
            "calendar reminders use the caller's default"
        )
        assertEqual(
            MeetingPromptHeuristics.adHocCallPromptTimeoutSeconds,
            60,
            "the live-call prompt should stay up a full minute"
        )
    }

    runSuite("MissedCallNudgePolicy.shouldNudge — nudges long unrecorded calls, respects every gate") {
        let now = Date(timeIntervalSince1970: 100_000)
        let longCall = MissedCallNudgePolicy.minimumCallDuration + 60

        assertTrue(
            MissedCallNudgePolicy.shouldNudge(
                duration: longCall, sawMeetingRecording: false, userDeclined: false, lastNudgeAt: nil, now: now
            ),
            "a long unrecorded call with no decline should nudge"
        )
        assertFalse(
            MissedCallNudgePolicy.shouldNudge(
                duration: longCall, sawMeetingRecording: true, userDeclined: false, lastNudgeAt: nil, now: now
            ),
            "a call that was recorded needs no nudge"
        )
        assertFalse(
            MissedCallNudgePolicy.shouldNudge(
                duration: longCall, sawMeetingRecording: false, userDeclined: true, lastNudgeAt: nil, now: now
            ),
            "an explicit 'not now' on the prompt means the nudge must stay quiet"
        )
        assertFalse(
            MissedCallNudgePolicy.shouldNudge(
                duration: MissedCallNudgePolicy.minimumCallDuration - 1,
                sawMeetingRecording: false, userDeclined: false, lastNudgeAt: nil, now: now
            ),
            "short calls are not worth interrupting for"
        )
        assertFalse(
            MissedCallNudgePolicy.shouldNudge(
                duration: longCall, sawMeetingRecording: false, userDeclined: false,
                lastNudgeAt: now.addingTimeInterval(-MissedCallNudgePolicy.nudgeCooldown + 60), now: now
            ),
            "back-to-back calls must not stack nudges inside the cooldown"
        )
        assertTrue(
            MissedCallNudgePolicy.shouldNudge(
                duration: longCall, sawMeetingRecording: false, userDeclined: false,
                lastNudgeAt: now.addingTimeInterval(-MissedCallNudgePolicy.nudgeCooldown - 60), now: now
            ),
            "once the cooldown passes a fresh missed call can nudge again"
        )
    }

    runSuite("MissedCallNudgePolicy.durationBucket — analytics stay coarse") {
        assertEqual(MissedCallNudgePolicy.durationBucket(for: 12 * 60), "10_to_20m", "12 minutes lands in the shortest bucket")
        assertEqual(MissedCallNudgePolicy.durationBucket(for: 25 * 60), "20_to_40m", "25 minutes lands in the middle bucket")
        assertEqual(MissedCallNudgePolicy.durationBucket(for: 70 * 60), "40m_plus", "long calls collapse into the open-ended bucket")
    }

    runSuite("MeetingPromptCallTelemetry — funnel buckets and signal kinds stay coarse and deterministic") {
        assertEqual(MeetingPromptCallTelemetry.durationBucket(for: 3 * 60), "1_to_5m", "short calls get the smallest bucket")
        assertEqual(MeetingPromptCallTelemetry.durationBucket(for: 7 * 60), "5_to_10m", "mid-short calls bucket correctly")
        assertEqual(MeetingPromptCallTelemetry.durationBucket(for: 15 * 60), "10_to_20m", "standard meetings bucket correctly")
        assertEqual(MeetingPromptCallTelemetry.durationBucket(for: 30 * 60), "20_to_40m", "half-hour meetings bucket correctly")
        assertEqual(MeetingPromptCallTelemetry.durationBucket(for: 90 * 60), "40m_plus", "long meetings collapse into the open bucket")

        assertEqual(
            MeetingPromptCallTelemetry.signalKinds(micSeen: true, speakerSeen: true, cameraSeen: true),
            "camera+mic+output",
            "signal kinds join sorted so dashboards get stable enum values"
        )
        assertEqual(
            MeetingPromptCallTelemetry.signalKinds(micSeen: false, speakerSeen: true, cameraSeen: false),
            "output",
            "a listen-only call reports the output signal alone"
        )
        assertEqual(
            MeetingPromptCallTelemetry.signalKinds(micSeen: false, speakerSeen: false, cameraSeen: false),
            "none",
            "an empty signal set stays an explicit enum value"
        )
    }

    runSuite("MeetingPromptCallTelemetry.promptOutcome — recorded beats declined beats ignored beats no_prompt") {
        assertEqual(
            MeetingPromptCallTelemetry.promptOutcome(promptShown: true, wasRecorded: true, userDeclined: true),
            .recorded,
            "a recording is the terminal success no matter what happened before"
        )
        assertEqual(
            MeetingPromptCallTelemetry.promptOutcome(promptShown: true, wasRecorded: false, userDeclined: true),
            .declined,
            "an explicit 'not now' is a decision, not a miss"
        )
        assertEqual(
            MeetingPromptCallTelemetry.promptOutcome(promptShown: true, wasRecorded: false, userDeclined: false),
            .ignored,
            "a prompt that fired but got no interaction is the 'never saw it' bucket"
        )
        assertEqual(
            MeetingPromptCallTelemetry.promptOutcome(promptShown: false, wasRecorded: false, userDeclined: false),
            .noPrompt,
            "a call we detected but never prompted for is a product gap, not a user choice"
        )
    }

    runSuite("MeetingPromptCallTelemetry.dismissStreakBucket — 'keeps hitting not now' stays a coarse bucket") {
        assertEqual(MeetingPromptCallTelemetry.dismissStreakBucket(1), "1", "a first dismissal is its own bucket")
        assertEqual(MeetingPromptCallTelemetry.dismissStreakBucket(2), "2", "a second dismissal is its own bucket")
        assertEqual(MeetingPromptCallTelemetry.dismissStreakBucket(5), "3_plus", "streaks collapse past three")
    }
}
