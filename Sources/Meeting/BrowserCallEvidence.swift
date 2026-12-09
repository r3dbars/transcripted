// BrowserCallEvidence.swift
// Pure "is this browser mic use really a call?" policy for the detected-call
// prompt. Foundation only, so the fast-test runner can pin every rule.
//
// Why this exists: MicActivityMonitor can only say *which process* holds the
// mic, and for a browser that is a shared helper (`com.google.Chrome.helper`,
// `com.apple.WebKit.GPU`). Every browser mic user used to become a Google Meet
// call, so ChatGPT or Claude voice, web dictation, Loom and voice search all
// raised "Call detected in your browser". In 30 days that prompt was dismissed
// far more often than it was used (customers/pain-points.md #4).
//
// The evidence ladder, strongest first:
// 1. A window title that only exists during a call (a Meet tab, the Zoom web
//    client, a Teams meeting window), in any window of that browser
//    -> prompt right away, named after the provider. Sticky for the session.
// 2. The focused window is a call app whose title does not prove a call is
//    on (Teams chat, a Slack huddle, WhatsApp, Discord) -> prompt after
//    `corroboratedDelay`, as the generic browser call.
// 3. The focused window is a known non-call site (ChatGPT, Claude, Loom...)
//    -> no prompt while it is in front. When it was in front as the browser
//    took the mic, no prompt for the whole session after a switch to an
//    ordinary page. A title from step 1, or coming back to a call site, can
//    still win.
// 4. The browser is also playing audio, or the camera is on -> prompt after
//    `corroboratedDelay` of continuous mic use.
// 5. Mic only -> prompt after `uncorroboratedDelay`.
//
// Known gap: the title of a window is its active tab. A Meet tab that sits
// behind a focused ChatGPT tab in the same window from the very first read
// is not seen until the user looks at it again. The first read happens a few
// seconds after joining, while the Meet tab is almost always in front.
//
// The camera only corroborates. PostHog (30 days to 2026-09-23, CI builds
// excluded) showed camera-on browser prompts were recorded 11% of the time vs
// 20% with the camera off, and only 48% of recorded browser calls had the
// camera on, so it is neither proof of a call nor needed for one.
//
// Window titles come from Accessibility, which Transcripted holds for
// paste-back when dictation is on. No new permission, and it is never asked
// for: without it there are no titles and only the timing rules apply.
// Titles are classified in memory and dropped: they are never logged, stored,
// or sent anywhere. Only the verdict enum leaves this file.

import Foundation

/// One browser window's title as read through Accessibility.
struct BrowserWindowTitle: Equatable {
    let title: String
    /// This browser's AX focused window, even if the browser is in the
    /// background. Prompting uses this so a background Chrome tab still
    /// decides call-site vs not-call, matching main.
    let isFocused: Bool
    /// The Mac's front window: this browser is frontmost and this window is
    /// AX focused. Auto-record uses this so a background Meet tab cannot
    /// start capture.
    let isSystemFront: Bool

    init(title: String, isFocused: Bool, isSystemFront: Bool? = nil) {
        self.title = title
        self.isFocused = isFocused
        self.isSystemFront = isSystemFront ?? isFocused
    }

    /// AX focused on a background browser is not the Mac's front window.
    static func isSystemFront(appPID: Int32, frontmostPID: Int32?, windowIsAppFocused: Bool) -> Bool {
        windowIsAppFocused && frontmostPID == appPID
    }
}

/// What the browser window titles say about the current mic use.
enum BrowserCallTitleVerdict: Equatable {
    /// A window title that only exists while a call is on (a Meet tab, the
    /// Zoom web client, a Teams meeting). Proof enough to prompt now.
    case call(provider: MeetingPromptProvider)
    /// The focused window is a call app or site, but its title does not say a
    /// call is on (Teams chat, a Slack huddle, WhatsApp, Discord). Corroborates
    /// a browser mic; `provider` is set when the site maps to one of ours.
    case callSite(provider: MeetingPromptProvider?)
    /// The focused window is a site that uses the mic for something that is
    /// not a call (voice assistants, screen recorders, dictation).
    case notCall
    /// Nothing recognizable, or no titles (Accessibility off, no windows).
    case unknown
}

/// How strong the evidence behind an ad-hoc prompt is. Coarse enum only; it is
/// the `call_evidence` analytics property.
enum MeetingPromptCallEvidence: String, Equatable {
    /// Not an ad-hoc browser decision (calendar prompts, runtime prompts).
    case none
    /// A native conferencing app (Zoom, Teams, FaceTime, Webex) is the source.
    case nativeApp = "native_app"
    /// A browser window title that only exists during a call names it (a
    /// Meet tab, the Zoom web client, a Teams meeting).
    case tabTitle = "tab_title"
    /// The focused browser window is a call app or site whose title does not
    /// prove a call is on (Teams chat, a Slack huddle, WhatsApp).
    case callSite = "call_site"
    /// A browser holds the mic (or is frontmost) while the camera is on.
    /// Corroboration only, not proof (see the header).
    case camera
    /// A browser holds the mic and is playing audio.
    case micAndOutput = "mic_and_output"
    /// A browser has held the mic for a while with nothing else to go on.
    case micOnly = "mic_only"
    /// The focused browser window is a known non-call site (ChatGPT voice,
    /// Loom). Only on `not_a_call` suppressions; it never prompts.
    case nonCallSite = "non_call_site"

    /// A browser call named by a title that only exists during a call.
    var isNamedBrowserCall: Bool {
        self == .tabTitle
    }

    /// Browser evidence that is only a guess from how long the mic was held
    /// and what else was going on. Includes the camera: it corroborates but
    /// does not prove a call (see `BrowserCallEvidence`).
    var isUnverifiedBrowserCall: Bool {
        self == .camera || self == .micAndOutput || self == .micOnly
    }

    /// Any browser prompt.
    var isBrowserCall: Bool {
        self == .tabTitle || self == .callSite || isUnverifiedBrowserCall
    }

    /// Whether a Not now to this prompt may quiet every prompt for its
    /// provider. Only when the provider is certain (a native app, a named
    /// call tab); otherwise a Not now to a guess would hide a real call.
    var quietsProviderOnDismiss: Bool {
        self == .none || self == .nativeApp || self == .tabTitle
    }
}

enum BrowserCallEvidence {
    // MARK: Timing

    /// How long a browser must hold the mic, while also playing audio, with
    /// the camera on, or with a call app focused, before it prompts. Long
    /// enough that voice search and short dictation never reach it; short
    /// enough that a real call still gets its prompt inside the first minute.
    static let corroboratedDelay: TimeInterval = 20
    /// How long a browser must hold the mic with nothing else to go on (no
    /// call title, no camera, no audio playing back).
    static let uncorroboratedDelay: TimeInterval = 60
    /// While a browser holds the mic and the titles have not named a call, the
    /// detector re-reads them this often, so switching to the Meet tab (or the
    /// wait running out) is noticed without waiting for the slow poll.
    static let titleRecheckInterval: TimeInterval = 15
    /// Re-read cadence once a session is known to be a non-call site. Only a
    /// named call tab can still change the answer, so there is no hurry.
    static let nonCallSiteRecheckInterval: TimeInterval = 60
    /// How long a browser can let go of the mic without ending its session.
    /// Safari releases the mic while a call is muted; each unmute must not
    /// restart the wait or forget the tab title.
    static let micReleaseGrace: TimeInterval = 30
    /// A known non-call site only sticks for the session when it is in front
    /// this soon after the browser took the mic: then it is almost surely the
    /// one using it. Seen later (notes in Claude during a call), it only
    /// holds the prompt back while it stays in front.
    static let nonCallSiteStickyWindow: TimeInterval = 10
    /// A call shortcut (a Helium Meet PWA) opened this close to the mic
    /// starting is the thing that took the mic, even if another app in the
    /// family is in front. Wider than the non-call sticky window so a
    /// calendar link that opens the shortcut, then leaves Calendar in front,
    /// still counts.
    static let callShortcutActivationSlack: TimeInterval = 15
    /// How long the first title read may hold the prompt. A hung Accessibility
    /// read must not keep a real call quiet; after this the timing rules run,
    /// and a late title can still upgrade or suppress before the wait ends.
    static let titleReadGiveUp: TimeInterval = 1

    struct Timing: Equatable {
        var corroboratedDelay: TimeInterval
        var uncorroboratedDelay: TimeInterval
        var titleRecheckInterval: TimeInterval
        var nonCallSiteRecheckInterval: TimeInterval = BrowserCallEvidence.nonCallSiteRecheckInterval
        var micReleaseGrace: TimeInterval = BrowserCallEvidence.micReleaseGrace
        var nonCallSiteStickyWindow: TimeInterval = BrowserCallEvidence.nonCallSiteStickyWindow
        var titleReadGiveUp: TimeInterval = BrowserCallEvidence.titleReadGiveUp
        /// Minimum spacing between title reads within one browser session.
        /// Several sensor edges can land in the same second; one read answers
        /// all of them.
        var titleReadSpacing: TimeInterval = 2

        static let standard = Timing(
            corroboratedDelay: BrowserCallEvidence.corroboratedDelay,
            uncorroboratedDelay: BrowserCallEvidence.uncorroboratedDelay,
            titleRecheckInterval: BrowserCallEvidence.titleRecheckInterval
        )
    }

    // MARK: Decision

    enum Decision: Equatable {
        /// Offer the prompt now. `provider` is set when a title named the
        /// call (or the focused call site maps to one of ours); `nil` is the
        /// generic browser call.
        case prompt(provider: MeetingPromptProvider?, evidence: MeetingPromptCallEvidence)
        /// Not enough evidence yet; look again at `recheckAt`.
        case wait(recheckAt: Date)
        /// This mic use is not a call; stay quiet.
        case notACall
    }

    /// Decides what to do about a browser that has held the mic since
    /// `micSince` (the moment the monitor confirmed it). `verdict` is the
    /// session's verdict, with the sticky rules already applied by the caller.
    static func decide(
        verdict: BrowserCallTitleVerdict,
        cameraInUse: Bool,
        browserPlayingAudio: Bool,
        micSince: Date,
        now: Date,
        timing: Timing = .standard
    ) -> Decision {
        let evidence: MeetingPromptCallEvidence
        var provider: MeetingPromptProvider?
        switch verdict {
        case .call(let named):
            return .prompt(provider: named, evidence: .tabTitle)
        case .notCall:
            return .notACall
        case .callSite(let site):
            evidence = .callSite
            provider = site
        case .unknown:
            if browserPlayingAudio {
                evidence = .micAndOutput
            } else if cameraInUse {
                evidence = .camera
            } else {
                evidence = .micOnly
            }
        }

        let delay = evidence == .micOnly ? timing.uncorroboratedDelay : timing.corroboratedDelay
        let promptAt = micSince.addingTimeInterval(delay)
        if now >= promptAt {
            return .prompt(provider: provider, evidence: evidence)
        }
        // Re-read titles on the recheck cadence, but never later than the
        // moment the wait runs out.
        return .wait(recheckAt: min(promptAt, now.addingTimeInterval(timing.titleRecheckInterval)))
    }

    // MARK: App shortcuts

    /// The call a Chromium app shortcut is for, from its start URL, or `nil`.
    /// The URL is classified and dropped: a Meet shortcut is
    /// `https://meet.google.com/...`, including the landing page. A meeting
    /// code in the path is not proof a call is on, so this is a call site,
    /// not a named tab. Chat, Calendar and Gmail shortcuts do not match.
    static func callShortcutProvider(forURL raw: String) -> MeetingPromptProvider? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let host = URLComponents(string: trimmed)?.host?.lowercased() else { return nil }
        let bare = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        switch bare {
        case "meet.google.com":
            return .googleMeet
        case "teams.microsoft.com", "teams.live.com":
            return .teams
        case "zoom.us", "app.zoom.us":
            return .zoom
        default:
            return nil
        }
    }

    /// Which call shortcut is using the shared mic helper, if either signal
    /// says so. The shortcut in front wins. Otherwise a shortcut that opened
    /// as the mic was taken (a calendar link) wins, so a ChatGPT tab in the
    /// main browser cannot veto it. A shortcut left open from long before the
    /// mic started does not: ChatGPT voice with Meet sitting in the background
    /// stays a non-call.
    static func claimedCallShortcut(
        frontmostShortcut: MeetingPromptProvider?,
        recentProvider: MeetingPromptProvider?,
        recentActivationAt: Date?,
        sessionStartedAt: Date,
        slack: TimeInterval = callShortcutActivationSlack
    ) -> MeetingPromptProvider? {
        if let frontmostShortcut { return frontmostShortcut }
        guard let recentProvider, let recentActivationAt else { return nil }
        let delta = recentActivationAt.timeIntervalSince(sessionStartedAt)
        guard abs(delta) <= slack else { return nil }
        return recentProvider
    }

    /// `nil` while the first title read should still hold the prompt; `.unknown`
    /// once that hold has run out, so the timing rules can start.
    static func verdictBeforeTitleReadLands(
        pendingFor: TimeInterval,
        giveUp: TimeInterval
    ) -> BrowserCallTitleVerdict? {
        pendingFor >= giveUp ? .unknown : nil
    }

    // MARK: Title classification

    /// Classifies the titles of every window of the browsers holding the mic.
    ///
    /// A title that only exists during a call wins from any window, because
    /// the call may sit in a window the user is not looking at. Everything
    /// else only counts from the focused window: a Teams chat or WhatsApp tab
    /// left open all day says nothing about who holds the mic right now.
    /// Mail and calendar windows are skipped for everything but a Meet
    /// meeting code, since an invite's subject ("Zoom meeting with Ana")
    /// reads like a call.
    static func classify(_ windows: [BrowserWindowTitle]) -> BrowserCallTitleVerdict {
        var focusedNormalizedTitle: String?
        for window in windows {
            let title = normalized(window.title)
            if let provider = inCallProvider(normalizedTitle: title) {
                return .call(provider: provider)
            }
            if focusedNormalizedTitle == nil, window.isFocused, !isMailOrCalendarTitle(title) {
                focusedNormalizedTitle = title
            }
        }
        guard let focusedTitle = focusedNormalizedTitle else { return .unknown }
        // A call app beats a non-call word in the same title ("Copilot |
        // Microsoft Teams" is Teams).
        if let site = callSite(normalizedTitle: focusedTitle) {
            return .callSite(provider: site)
        }
        if isNonCallSite(normalizedTitle: focusedTitle) {
            return .notCall
        }
        return .unknown
    }

    /// Meet's lobby / pre-join screen: "Ready to join", or a title that is
    /// only the meeting code (`Meet - abc-defg-hij`). Named in-call titles
    /// (`Meet - Weekly sync`) are not.
    static func isMeetPreJoinTitle(_ rawTitle: String) -> Bool {
        let title = normalized(rawTitle)
        if matches(meetPreJoinRegex, in: title) {
            return true
        }
        return isMeetCodeOnlyTitle(title)
    }

    /// The focused/front window's in-call provider, if that window names a
    /// call. Auto-record uses this so a Meet tab in the background cannot
    /// start capture. Prompting still classifies every window.
    static func focusedInCallProof(
        in windows: [BrowserWindowTitle]
    ) -> (provider: MeetingPromptProvider, isMeetPreJoin: Bool)? {
        guard let focused = windows.first(where: \.isSystemFront) else { return nil }
        guard let provider = inCallProvider(forTitle: focused.title) else { return nil }
        return (provider, provider == .googleMeet && isMeetPreJoinTitle(focused.title))
    }

    /// The provider when `rawTitle` only exists while a call is on, else `nil`.
    static func inCallProvider(forTitle rawTitle: String) -> MeetingPromptProvider? {
        inCallProvider(normalizedTitle: normalized(rawTitle))
    }

    private static func inCallProvider(normalizedTitle title: String) -> MeetingPromptProvider? {
        guard !title.isEmpty else { return nil }
        // A title that leads with a Meet code is a Meet tab wherever it is.
        if leadsWithMeetCode(title) {
            return .googleMeet
        }
        guard !isMailOrCalendarTitle(title) else { return nil }
        if title.hasPrefix("meet - ") {
            return .googleMeet
        }
        // The Zoom web client's call window ("Zoom Meeting", maybe followed
        // by the browser's own suffix). "Zoom Meetings - Zoom Support" is not.
        if isExactlyOrFollowedBySeparator(title, "zoom meeting")
            || isExactlyOrFollowedBySeparator(title, "zoom webinar") {
            return .zoom
        }
        // Teams web names the window after the meeting or call itself.
        if title.contains("microsoft teams"),
           teamsInCallPrefixes.contains(where: { title.hasPrefix($0) }) {
            return .teams
        }
        return nil
    }

    /// `nil` when the title is not a call app or site; `.some(provider)` when
    /// it is, with the provider when we have one for it. Only meaningful for
    /// the focused window.
    static func callSite(forTitle rawTitle: String) -> MeetingPromptProvider?? {
        let title = normalized(rawTitle)
        guard !isMailOrCalendarTitle(title) else { return nil }
        return callSite(normalizedTitle: title)
    }

    private static func callSite(normalizedTitle title: String) -> MeetingPromptProvider?? {
        guard !title.isEmpty else { return nil }
        if title.contains("google meet") {
            return .some(.googleMeet)
        }
        if title.contains("microsoft teams") {
            return .some(.teams)
        }
        if title.hasPrefix("zoom") || title.contains("zoom workplace")
            || title.contains("| zoom") || title.contains("- zoom") {
            return .some(.zoom)
        }
        if title.contains("webex") {
            return .some(.webex)
        }
        if title.contains("facetime") {
            return .some(.facetime)
        }
        if matches(otherCallSurfaceRegex, in: title) {
            return .some(nil)
        }
        return nil
    }

    static func isNonCallSite(title rawTitle: String) -> Bool {
        isNonCallSite(normalizedTitle: normalized(rawTitle))
    }

    private static func isNonCallSite(normalizedTitle title: String) -> Bool {
        guard !title.isEmpty else { return false }
        return matches(nonCallSiteRegex, in: title)
    }

    /// Precompiled whole-word alternation regex so "loom" does not match
    /// "Bloomberg" and "gather" does not match "gathering", with zero
    /// per-call regex compilation.
    private static func wholeWordAlternationRegex(for markers: [String]) -> NSRegularExpression {
        let alternation = markers.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        return try! NSRegularExpression(pattern: "(^|[^a-z0-9])(?:" + alternation + ")($|[^a-z0-9])")
    }

    private static func matches(_ regex: NSRegularExpression, in text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }

    private static let unreadBadgeRegex = try! NSRegularExpression(pattern: #"^\(\d+\)\s*"#)
    private static let leadsWithMeetCodeRegex = try! NSRegularExpression(
        pattern: #"^(meet - )?[a-z]{3}-[a-z]{4}-[a-z]{3}($|[^a-z-])"#
    )
    private static let browserSuffixRegex = try! NSRegularExpression(
        pattern: #" - (google chrome|safari|microsoft edge|arc|brave|firefox|dia).*$"#
    )
    private static let meetCodeOnlyRegex = try! NSRegularExpression(
        pattern: #"^(meet - )?[a-z]{3}-[a-z]{4}-[a-z]{3}$"#
    )
    private static let meetPreJoinRegex = wholeWordAlternationRegex(for: meetPreJoinMarkers)
    private static let otherCallSurfaceRegex = wholeWordAlternationRegex(for: otherCallSurfaceMarkers)
    private static let nonCallSiteRegex = wholeWordAlternationRegex(for: nonCallSiteMarkers)

    private static func isExactlyOrFollowedBySeparator(_ title: String, _ prefix: String) -> Bool {
        guard title.hasPrefix(prefix) else { return false }
        let rest = title.dropFirst(prefix.count)
        return rest.isEmpty || rest.hasPrefix(" - ") || rest.hasPrefix(" | ")
    }

    /// Meet tab titles in a call or its pre-join screen look like
    /// "Meet - abc-defg-hij" or "Meet – Weekly sync" (Chrome may append
    /// " - Google Chrome" and a profile name); a title can also start with
    /// the code itself. The code has to lead the title (after "Meet - ") so
    /// a slug that happens to be 3-4-3 letters somewhere in a page title does
    /// not match. "Meet - <name>" without a code only counts outside mail
    /// and calendar pages (see `inCallProvider`). The Meet home page ("Google
    /// Meet") is often left open all day, so it is only a call site.
    private static func leadsWithMeetCode(_ title: String) -> Bool {
        matches(leadsWithMeetCodeRegex, in: title)
    }

    /// A title that is only the Meet code (plus an optional browser suffix).
    /// That is the pre-join lobby for an unnamed meeting; once you are in
    /// the call the tab usually picks up the meeting name.
    private static func isMeetCodeOnlyTitle(_ title: String) -> Bool {
        let range = NSRange(title.startIndex..<title.endIndex, in: title)
        let page: String
        if let suffixMatch = browserSuffixRegex.firstMatch(in: title, range: range),
           let swiftRange = Range(suffixMatch.range, in: title) {
            page = String(title[..<swiftRange.lowerBound])
        } else {
            page = title
        }
        return matches(meetCodeOnlyRegex, in: page)
    }

    private static let meetPreJoinMarkers: [String] = [
        "ready to join",
        "ask to join",
        "waiting to join",
        "you'll join",
        "you will join",
    ]

    /// Teams web window titles during a meeting or call ("Meeting with Ana |
    /// Microsoft Teams", "Call with Sam | Microsoft Teams"). Chat, calendar
    /// and activity pages do not start this way. English only: in another
    /// UI language a Teams meeting falls back to the call-site rule (the
    /// focused Teams window waits 20 s and gets the generic prompt).
    static let teamsInCallPrefixes: [String] = [
        "meeting with ",
        "meeting in ",
        "meeting now",
        "call with ",
        "call in progress",
    ]

    /// Mail and calendar pages: an invite's subject or event name can read
    /// like a call ("Zoom meeting with Ana - Gmail") without one going on.
    /// Matched as the app's own title part (" - Gmail", "Inbox - ..."), so a
    /// meeting named "Q3 calendar planning" is not mistaken for one.
    private static func isMailOrCalendarTitle(_ title: String) -> Bool {
        mailOrCalendarMarkers.contains { marker in
            title == marker || title.hasPrefix(marker + " - ") || title.hasPrefix(marker + " | ")
                || title.contains(" - " + marker) || title.contains(" | " + marker)
        }
    }

    static let mailOrCalendarMarkers: [String] = [
        "gmail",
        "outlook",
        "yahoo mail",
        "proton mail",
        "fastmail",
        "icloud mail",
        "inbox",
        "google calendar",
        "calendar",
    ]

    /// Call apps and sites with no in-call title we can trust. They
    /// corroborate a browser mic only while focused, and the prompt keeps the
    /// generic browser title.
    static let otherCallSurfaceMarkers: [String] = [
        "huddle",            // Slack huddles in the browser
        "whereby",
        "jitsi meet",
        "discord",
        "gather",
        "riverside",
        "streamyard",
        "goto meeting",
        "gotomeeting",
        "ringcentral",
        "bluejeans",
        "amazon chime",
        "zoho meeting",
        "livestorm",
        "skype",
        "whatsapp",
        "messenger call",
        "video call",
    ]

    /// Sites that hold the mic for something other than a call. Matched only
    /// against the focused window. Pages people keep in front during a call
    /// (Google Docs for notes, YouTube) are deliberately not listed: a
    /// non-call verdict sticks for the session, so it has to be a site whose
    /// own mic use is the likely one.
    static let nonCallSiteMarkers: [String] = [
        "chatgpt",
        "claude",
        "gemini",
        "grok",
        "perplexity",
        "copilot",
        "loom",
        "otter.ai",
        "duolingo",
        "character.ai",
        "elevenlabs",
        "speechify",
        "dictation",
        "speech to text",
        "voice recorder",
        "online mic test",
        "mic test",
        "microphone test",
    ]

    private static func normalized(_ title: String) -> String {
        let lowered = title
            .replacingOccurrences(of: "\u{2013}", with: "-") // en dash
            .replacingOccurrences(of: "\u{2014}", with: "-") // em dash
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        // Drop a leading unread badge such as "(3) " so prefix rules still see
        // the page's own title.
        guard lowered.hasPrefix("(") else { return lowered }
        let range = NSRange(lowered.startIndex..<lowered.endIndex, in: lowered)
        if let match = unreadBadgeRegex.firstMatch(in: lowered, range: range),
           let swiftRange = Range(match.range, in: lowered) {
            return String(lowered[swiftRange.upperBound...])
        }
        return lowered
    }
}
