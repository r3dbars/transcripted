import SwiftUI
import AppKit
import TranscriptedCore

@MainActor
final class TranscriptedSettingsWindowController: NSWindowController, NSWindowDelegate {
    private let speakerPeopleModel: SpeakerPeopleSettingsViewModel
    private let navigationModel: TranscriptedSettingsNavigationModel
    /// Owned here, not by the view, so a closed window can hold Today's
    /// rebuilds and hand the newest one over before it shows again.
    private let todayViewModel: TodayViewModel
    private let libraryTotals: LibraryTotalsModel
    /// Owned here too: closing the window has to turn its library refresh
    /// off right away, not whenever SwiftUI next updates the closed root.
    private let homeViewModel: HomeViewModel
    private let hostingController: NSHostingController<TranscriptedSettingsView>
    /// Holds the SwiftUI root, and takes it out of the window while closed.
    private let contentHost: SettingsWindowContentHost
    /// After the first `present()`, `window.frame` is the user's position (or
    /// the placement we just applied). Before that, the constructor origin
    /// `(0, 0)` is not a saved frame — passing it in would keep the window
    /// in a corner.
    private var hasPlacedWindow = false

    init(appState: TranscriptedAppState, actions: TranscriptedSettingsActions) {
        let speakerDatabase = appState.meetingSession.speakerStoreForSettings()
        let speakerPeopleModel = SpeakerPeopleSettingsViewModel(
            speakerDatabase: speakerDatabase,
            // Read for each snapshot and edit, so a library moved while this
            // window lives is still the one the Speakers page reads and rewrites.
            // Fail-closed: an offline custom library reads as nil, never as
            // the default library.
            transcriptDirectoryProvider: { MeetingStoragePaths.speakerReviewTranscriptsFolder },
            preferredClipsDirectory: MeetingStoragePaths.speakerClipsFolder,
            voiceprintMigrationGate: appState.meetingSession.speakerMigrationForSettings
        )
        self.speakerPeopleModel = speakerPeopleModel
        self.navigationModel = TranscriptedSettingsNavigationModel()
        let todayViewModel = TodayViewModel()
        self.todayViewModel = todayViewModel
        let libraryTotals = LibraryTotalsModel(loader: { LibraryTotalsModel.scanLibrary(previous: $0) })
        self.libraryTotals = libraryTotals
        let homeViewModel = HomeViewModel()
        self.homeViewModel = homeViewModel
        self.hostingController = NSHostingController(
            rootView: TranscriptedSettingsView(
                appState: appState,
                navigation: navigationModel,
                speakerPeopleModel: speakerPeopleModel,
                todayViewModel: todayViewModel,
                libraryTotals: libraryTotals,
                homeViewModel: homeViewModel,
                actions: actions
            )
        )

        let contentHost = SettingsWindowContentHost(content: hostingController)
        self.contentHost = contentHost
        let window = TranscriptedSettingsWindow.make(contentViewController: contentHost)

        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func present(page requested: TranscriptedSettingsPage = .home, source: String = "unknown") {
        guard let window else { return }
        // The retired file page opens Meetings, and reports it as Meetings.
        let page = requested.redirected
        // Only place a window that isn't up yet. One already on screen (⌘F,
        // Find, "Open meeting") stays where the person left it, and a full
        // screen one would otherwise be shrunk back to a centered window.
        let placesWindow = !window.isVisible && !window.styleMask.contains(.fullScreen)
        let frame = placesWindow ? plannedFrame(for: window) : window.frame
        if window.frame != frame {
            window.setFrame(frame, display: false)
        }
        navigationModel.isWindowOpen = true
        // Settings opening is one of the two moments agent search checks
        // whether an agent is in use (the other is launch).
        AgentSearchModelController.shared.checkForAgentUse()
        speakerPeopleModel.setShown(true)
        speakerPeopleModel.refresh()
        navigationModel.present(page: page, source: source) {
            navigationModel.lastPresentedAt = Date()
            AnalyticsReporter.track(
                "settings_opened",
                properties: [
                    "page_id": page.analyticsValue,
                    "source": source,
                ]
            )
        }
        // Publish anything Today built while closed before the first frame.
        todayViewModel.windowWillShow()
        // Back in the window before it shows, after the presentation above,
        // so the root's presentation task runs once, for this presentation.
        contentHost.attachContent()
        window.makeKeyAndOrderFront(nil)
        // Recent macOS can ignore a pre-show setFrame and drop an unplaced
        // window in the bottom-trailing corner. Re-apply after orderFront.
        if placesWindow, window.frame != frame {
            window.setFrame(frame, display: true)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// A Dock click on a minimized main window brings it back as it was, on
    /// the page it was minimized on, instead of reopening it on Meetings.
    /// Returns false when the window isn't minimized, so the caller presents.
    func restoreIfMiniaturized() -> Bool {
        guard let window, window.isMiniaturized else { return false }
        window.deminiaturize(nil)
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    private func plannedFrame(for window: NSWindow) -> CGRect {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return window.frame }

        let visibleFrames = screens.map(\.visibleFrame)
        let mouse = NSEvent.mouseLocation
        let preferred = screens.first { NSMouseInRect(mouse, $0.frame, false) }?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? visibleFrames[0]

        let saved: CGRect?
        if hasPlacedWindow {
            saved = window.frame
        } else if window.setFrameUsingName(TranscriptedSettingsWindow.frameAutosaveName) {
            saved = window.frame
        } else {
            saved = nil
        }
        window.setFrameAutosaveName(TranscriptedSettingsWindow.frameAutosaveName)
        hasPlacedWindow = true

        let size = window.frame.size
        let windowSize = (size.width >= 1 && size.height >= 1)
            ? size
            : MainWindowFramePolicy.defaultSize
        return MainWindowFramePolicy.frame(
            savedFrame: saved,
            windowSize: windowSize,
            visibleFrames: visibleFrames,
            preferredVisibleFrame: preferred
        )
    }

    /// Opens (or surfaces) the window on the Speakers page and asks the search
    /// field to take focus. Backs the ⌘F "Find Speaker" menu command.
    func focusSpeakerSearch(source: String) {
        present(page: .people, source: source)
        speakerPeopleModel.requestSearchFocus()
    }

    func focusHomeFind(source: String) {
        present(page: .home, source: source)
        navigationModel.requestHomeFindFocus()
    }

    /// Opens the Meetings page and, when a transcript is given, expands that
    /// meeting. Backs the Open button on a meeting in the Notch island.
    func revealMeeting(transcriptURL: URL?, source: String) {
        present(page: .home, source: source)
        if let transcriptURL {
            navigationModel.requestHomeRevealMeeting(transcriptURL: transcriptURL)
        }
    }

    /// Runs after each Settings page change (hang-report `open_screen`).
    func setPageChangeHandler(_ handler: @escaping () -> Void) {
        navigationModel.onSelect = handler
    }

    /// Screen id the debug control surface reports. Nil when the window is closed.
    func automationScreenName() -> String? {
        navigationModel.isWindowOpen ? navigationModel.selectedPage.analyticsValue : nil
    }

    func windowWillClose(_ notification: Notification) {
        SpeakerClipPlayback.stop()
        // Not a cancel: Home's search, playback and Today's data stay as they
        // are, so reopening shows the same window. Hidden work is gated on this.
        navigationModel.windowDidClose()
        speakerPeopleModel.setShown(false)
        // Here, not from the view: the root can come out of the window before
        // SwiftUI runs its `isWindowOpen` change, and then nothing would turn
        // the library refresh off. The reopen's presentation turns it back on.
        homeViewModel.setShown(false)
        libraryTotals.setShown(false)
        todayViewModel.windowDidClose()
        // A closed window that keeps its SwiftUI root still re-renders it on
        // every change, activation, wake and appearance change (APPLE-MACOS-3K).
        // Take it out once the window is off screen; `present()` puts it back.
        // Views that keep state across a close check `isWindowOpen` in
        // their `onDisappear`.
        contentHost.windowWillClose()
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.contentHost.detachIfHidden() }
        }
    }

    // A close from full screen leaves full screen first, so the window can
    // still be up when the first try runs. Try again once it's down.
    func windowDidExitFullScreen(_ notification: Notification) {
        contentHost.detachIfHidden()
        // The window can still be ordering out when this arrives, and no
        // occlusion change may follow, so try once more on the next turn.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.contentHost.detachIfHidden() }
        }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        contentHost.detachIfHidden()
    }

    /// True while the SwiftUI root is in the window (tests).
    var isContentAttachedForTesting: Bool { contentHost.isContentAttached }
}
