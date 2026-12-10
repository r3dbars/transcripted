import Foundation
import Observation

@Observable
@MainActor
final class TranscriptedSettingsNavigationModel {
    var selectedPage: TranscriptedSettingsPage = .home
    var presentedPage: TranscriptedSettingsPage = .home
    var presentationSource = "unknown"
    var presentationID = UUID()
    /// True from `present()` until the window closes (not minimized or hidden).
    /// Work done for a window nobody can see is gated on it.
    var isWindowOpen = false
    /// The page the window closed on, until the next presentation.
    @ObservationIgnored private var pageAtClose: TranscriptedSettingsPage?
    /// Pages the window closed on and then reopened somewhere else. A close
    /// fires the page's `onDisappear`, which keeps its state for a reopen;
    /// reopening on another page never fires it again, so the shell runs
    /// that page's leaving work from here (`takePagesLeftWhileClosed`).
    @ObservationIgnored private var pagesLeftWhileClosed: Set<TranscriptedSettingsPage> = []
    /// When `present()` last ran. The app activation it causes would only
    /// repeat reads the presentation's full refresh already does.
    @ObservationIgnored var lastPresentedAt: Date?
    /// Told after every `select`, so hang reports can name the open page.
    @ObservationIgnored var onSelect: (() -> Void)?

    /// Bumped by ⌘F (Find Meetings). Home reveals and focuses its find bar
    /// via `.task(id:)` on this token, which also fires on mount — so the
    /// request survives navigating to Home from another page (a plain
    /// notification would be posted before Home's subscriber exists).
    var homeFindFocusToken = 0

    func requestHomeFindFocus() {
        homeFindFocusToken += 1
    }

    /// Bumped by the Notch island meeting's Open (and Home's own Open on a just-saved
    /// transcript). Home expands the meeting at `homeRevealMeetingURL` once
    /// it appears in the list, using the same mount-safe `.task(id:)` pattern
    /// as the find token.
    var homeRevealMeetingToken = 0
    private(set) var homeRevealMeetingURL: URL?

    func requestHomeRevealMeeting(transcriptURL: URL) {
        homeRevealMeetingURL = transcriptURL
        homeRevealMeetingToken += 1
    }

    /// Call from a control or window presentation with its known source, never from render callbacks.
    /// A retired page (`.files`) lands on the page that replaced it.
    func select(_ requested: TranscriptedSettingsPage, source: ProductUsageTelemetry.NavigationSource) {
        let page = requested.redirected
        let previous = selectedPage
        updateSelection(page, source: source)
        if previous != page {
            trackPageView(page, source: "navigation")
        }
    }

    /// The window closed (not minimized or hidden). Its page is kept so a
    /// reopen on another page knows what it left.
    func windowDidClose() {
        isWindowOpen = false
        pageAtClose = selectedPage
    }

    /// Pages left while the window was closed, once: each still owes its
    /// leaving work (stop playback, end a pending reveal, stop Stats scans).
    func takePagesLeftWhileClosed() -> Set<TranscriptedSettingsPage> {
        defer { pagesLeftWhileClosed = [] }
        return pagesLeftWhileClosed
    }

    /// One explicit window presentation owns one page view, regardless of render callbacks.
    func present(page requested: TranscriptedSettingsPage, source: String, beforePageView: () -> Void = {}) {
        let page = requested.redirected
        if let closedOn = pageAtClose {
            pageAtClose = nil
            pagesLeftWhileClosed.insert(closedOn)
        }
        // Back on that page: its state was kept for exactly this.
        pagesLeftWhileClosed.remove(page)
        presentedPage = page
        updateSelection(page, source: ProductUsageTelemetry.NavigationSource(rawValue: source) ?? .unknown)
        presentationSource = source
        presentationID = UUID()
        beforePageView()
        trackPageView(page, source: source)
    }

    private func updateSelection(_ page: TranscriptedSettingsPage, source: ProductUsageTelemetry.NavigationSource) {
        ProductUsageTelemetry.trackNavigation(
            destination: page.telemetryDestination,
            previous: selectedPage.telemetryDestination,
            source: source
        )
        selectedPage = page
        onSelect?()
    }

    private func trackPageView(_ page: TranscriptedSettingsPage, source: String) {
        AnalyticsReporter.track("settings_page_viewed", properties: [
            "page_id": page.analyticsValue,
            "source": source,
        ])
    }
}
