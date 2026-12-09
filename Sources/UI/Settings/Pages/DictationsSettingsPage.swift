import SwiftUI

/// The Settings > Dictations page. One card per saved dictation, grouped by
/// day (`QuietDictationCard` in `QuietDictationLibrary.swift`; the 2026-10
/// redesign). The daily Markdown file stays the
/// storage shape; this is presentation plus inline playback. Copy, reveal,
/// delete, and the STT call stay owned by the parent and arrive as closures.
///
/// Delete/undo routes through the app-wide `CaptureUndoManager` (not
/// page-local state) so a pending Undo offer survives navigating
/// away and back during the grace window.
struct DictationsSettingsPage: View {
    @ObservedObject var homeViewModel: HomeViewModel
    let homeCopiedRowID: String?
    /// All-time totals from the Stats snapshot; nil until it has loaded.
    var libraryTotals: StatsLibraryTotals? = nil
    let onStartDictation: () -> Void
    /// The dictation key and how it starts (hold or tap), for the empty state.
    let keyHint: TodayKeyHint
    let onLoadMoreDictations: () -> Void
    let onCopyDictation: (SavedDictationEntry) -> Void
    let dictationRowMenuItems: (SavedDictationEntry) -> [HomeRowMenuItem]
    /// Deletes a single dictation entry reversibly and stages the undo offer
    /// with `CaptureUndoManager.shared` (the shell owns the disk mutation).
    /// `nil` hides Delete from the card's ⋯ menu entirely.
    var onDeleteDictation: ((SavedDictationEntry) -> Void)? = nil
    /// Why Transcribe again can't run right now (dictating, recording,
    /// loading models, finishing a meeting), or nil when it can.
    var transcribeAgainUnavailableReason: String? = nil
    /// Local STT over 16 kHz mono samples. nil hides Transcribe again.
    var transcribeSamples: (([Float]) async throws -> String)? = nil
    /// Shows a Transcribe again failure; the closure retries, and is nil when
    /// trying again can't help (the audio or the entry is gone).
    var onTranscribeAgainFailure: ((String, (() -> Void)?) -> Void)? = nil
    /// Read when the page disappears: false means the window closed.
    var windowIsOpen: () -> Bool = { true }

    @StateObject private var playback = DictationPlaybackController()
    @StateObject private var audioInfo = DictationAudioInfoStore()
    @ObservedObject private var transcribeAgain = DictationTranscribeAgainRunner.shared
    @ObservedObject private var captureUndo = CaptureUndoManager.shared
    @StateObject private var search = DictationSearchModel()
    @State private var playbackSession: DictationPlaybackController.Session?
    @State private var searchQuery = ""
    @State private var findFieldFocusToken = 0
    @State private var clock = MeetingsPageClock.current()

    var body: some View {
        // The count comes from the cached Stats snapshot: this page only
        // reads a recent slice, so it must not scan the library for it.
        PageScaffold(
            title: "Dictations",
            // Never a count over "No dictations yet".
            status: PageStatus.make(count: PageCountLine.dictations(
                !isSearching && listSections.isEmpty ? nil : libraryTotals
            )),
            search: {
                HeaderSearchControl(
                    query: $searchQuery,
                    placeholder: "Search dictations",
                    helpText: "Search dictations (\u{2318}F)",
                    clearAccessibilityLabel: "Clear dictation filter",
                    toggleAutomationIdentifier: "transcripted.dictations.find.toggle",
                    fieldAutomationIdentifier: "transcripted.dictations.search.field",
                    focusRequestToken: findFieldFocusToken
                )
            }
        ) {
            homeDictationsListSection
        }
        // ⌘F expands and focuses the header search while this page is showing
        // (the window handles it before the menu's Find Meetings).
        .background {
            Button("Search dictations") {
                findFieldFocusToken += 1
            }
            .keyboardShortcut("f", modifiers: .command)
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        }
        .background {
            CaptureUndoToastOverlay(
                offers: undoOffers,
                manager: captureUndo
            )
        }
        .onAppear {
            clock = .current()
            search.resumeIfStale()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: DispatchQueue.main)) { _ in
            clock = .current()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange).receive(on: DispatchQueue.main)) { _ in
            clock = .current()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification).receive(on: DispatchQueue.main)) { _ in
            clock = .current()
        }
        // Session changes affect the two card shells involved. Seeks and
        // playhead ticks are handled by the active player's own view.
        .onReceive(playback.$session.removeDuplicates()) { playbackSession = $0 }
        .onDisappear {
            // A window close isn't leaving the page: playback keeps going.
            guard windowIsOpen() else {
                search.releaseLibraryForClosedWindow()
                return
            }
            playback.stop()
        }
        .onChange(of: searchQuery) { _, query in
            search.update(query: query)
        }
        // Read the library again when what's on disk moves under a search:
        // a refresh, a delete or its undo, a save or Transcribe again.
        .onReceive(homeViewModel.$dictationDaySections.dropFirst()) { nextSections in
            // @Published sends the new slice before replacing the current one.
            let currentEntries = homeViewModel.dictationDaySections.lazy.flatMap(\.items)
            let nextEntries = nextSections.lazy.flatMap(\.items)
            if !currentEntries.elementsEqual(nextEntries, by: { $0.id == $1.id }) {
                libraryChanged()
            }
        }
        .onChange(of: undoOffers.map(\.id)) { old, new in
            // Search can keep its snapshot during the grace window. Refresh
            // when an offer is resolved and its entry may have been restored.
            if !Set(old).isSubset(of: Set(new)) {
                libraryChanged()
            }
        }
        // Saves, deletes and undos post from background work; search state
        // is main-actor, so hop to main like the shell's subscription does.
        .onReceive(NotificationCenter.default.publisher(for: .dictationTranscriptDidSave).receive(on: DispatchQueue.main)) { _ in
            libraryChanged()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.settings.page.dictations")
    }

    /// A closed window keeps this page's subscriptions alive, so a change
    /// while closed only marks the search stale; it runs when the page shows.
    private func libraryChanged() {
        if windowIsOpen() {
            search.libraryChanged()
        } else {
            search.libraryChangedWhileClosed()
        }
    }

    private var isSearching: Bool {
        DictationSearch.isActive(query: searchQuery)
    }

    private var undoOffers: [UndoOffer] {
        captureUndo.offers.filter { DictationUndoID.isDictationUndoID($0.id) }
    }

    /// Regrouped with the page's clock, so headers carry the year for older
    /// days and roll over at midnight (as the Meetings page's do).
    private var listSections: [HomeDaySection<SavedDictationEntry>] {
        let sections = isSearching ? search.sections : homeViewModel.dictationDaySections
        let hasPendingDeletes = !undoOffers.isEmpty
        let entries = sections.lazy.flatMap(\.items).filter { entry in
            !hasPendingDeletes || !captureUndo.isPending(DictationUndoID.id(for: entry))
        }
        return DictationsPageSections.sections(Array(entries), clock: clock)
    }

    private var homeDictationsListSection: some View {
        HomeCaptureListSection(
            sections: listSections,
            emptyMessage: isSearching
                ? DictationSearch.emptyMessage(isSearchPassRunning: search.isSearching)
                : HomeCaptureListCopy.emptyDictations,
            emptyState: isSearching ? nil : EmptyState(
                symbolName: "mic",
                title: "No dictations yet",
                message: keyHint.dictationsEmptyMessage,
                primary: EmptyState.Action(
                    title: "Start a dictation",
                    automationIdentifier: "transcripted.home.dictations.empty.start",
                    perform: onStartDictation
                )
            ),
            // A background refresh of the recent slice shouldn't hide
            // search results behind a spinner.
            isLoading: isSearching ? false : homeViewModel.isLoading,
            isLoadingMore: isSearching ? false : homeViewModel.isLoadingMore,
            canLoadMore: isSearching ? search.canLoadMore : homeViewModel.canLoadMoreDictations,
            getID: { AnyHashable($0.id) },
            onLoadMore: {
                if isSearching {
                    search.loadMore()
                } else {
                    onLoadMoreDictations()
                }
            },
            showsRowDividers: false
        ) { entry in
            dictationRow(for: entry)
        }
    }

    private func dictationRow(for entry: SavedDictationEntry) -> some View {
        let isActivePlayback = playbackSession?.entryID == entry.id
        return QuietDictationCardRow(card: QuietDictationCard(
            entry: entry,
            isCopied: homeCopiedRowID == entry.id,
            audioInfo: audioInfo.info(for: entry),
            isTranscribingAgain: transcribeAgain.runningEntryID == entry.id,
            isActivePlayback: isActivePlayback,
            isPlaying: isActivePlayback && playbackSession?.phase == .playing,
            playback: playback,
            menuItems: menuItems(for: entry),
            onTogglePlayback: { togglePlayback(entry) },
            onCopy: { onCopyDictation(entry) },
            onLoadAudioInfo: { await audioInfo.load(entry) },
            onShowMore: {
                ProductUsageTelemetry.trackResult(kind: .dictation, action: .preview, surface: .dictations,
                                                  succeeded: true, artifactDate: entry.createdAt)
            }
        ))
        .equatable()
    }

    private func togglePlayback(_ entry: SavedDictationEntry) {
        let didToggle = playback.togglePlayback(entryID: entry.id) {
            audioInfo.playableURL(for: entry)
        }
        if !didToggle {
            NSSound.beep()
        }
    }

    private func transcribeAgainAvailability(for entry: SavedDictationEntry) -> DictationTranscribeAgainPolicy.Availability {
        DictationTranscribeAgainPolicy.availability(
            entryID: entry.id,
            hasAudio: transcribeSamples != nil && audioInfo.info(for: entry)?.isAvailable == true,
            runningEntryID: transcribeAgain.runningEntryID,
            globalUnavailableReason: transcribeAgainUnavailableReason
        )
    }

    private func startTranscribeAgain(_ entry: SavedDictationEntry) {
        guard let transcribeSamples,
              DictationTranscribeAgainPolicy.isEnabled(transcribeAgainAvailability(for: entry)) else { return }
        guard let url = audioInfo.playableURL(for: entry) else {
            onTranscribeAgainFailure?(DictationTranscribeAgainPolicy.missingAudio.message, nil)
            return
        }
        transcribeAgain.start(
            entry: entry,
            audioURL: url,
            transcribe: transcribeSamples,
            onFailure: { failure in
                onTranscribeAgainFailure?(failure.message, failure.canRetry ? { startTranscribeAgain(entry) } : nil)
            }
        )
    }

    /// The card's ⋯ menu: Transcribe again (only with kept audio), Show in
    /// Finder, and Delete. "Show in Finder" is the shell's reveal item
    /// (picked by its automation id) relabeled, so revealing stays one owned
    /// implementation. The shell's Open Markdown item stays off this menu,
    /// per the approved mockup.
    private func menuItems(for entry: SavedDictationEntry) -> [HomeRowMenuItem] {
        var items: [HomeRowMenuItem] = []

        let availability = transcribeAgainAvailability(for: entry)
        if let title = DictationTranscribeAgainPolicy.menuTitle(for: availability) {
            items.append(
                HomeRowMenuItem(
                    title: title,
                    symbolName: "arrow.clockwise",
                    isEnabled: DictationTranscribeAgainPolicy.isEnabled(availability),
                    automationIdentifier: DictationRowMenuIdentifier.transcribeAgain
                ) {
                    startTranscribeAgain(entry)
                }
            )
        }

        items.append(contentsOf: dictationRowMenuItems(entry).compactMap { item in
            guard item.automationIdentifier == DictationRowMenuIdentifier.reveal else { return nil }
            return HomeRowMenuItem(
                title: "Show in Finder",
                symbolName: item.symbolName,
                isEnabled: item.isEnabled,
                automationIdentifier: DictationRowMenuIdentifier.reveal,
                action: item.action
            )
        })

        if let onDeleteDictation {
            items.append(
                HomeRowMenuItem(title: "Delete", symbolName: "trash", isDestructive: true) {
                    playback.stop(entryID: entry.id)
                    onDeleteDictation(entry)
                }
            )
        }

        return items
    }
}
