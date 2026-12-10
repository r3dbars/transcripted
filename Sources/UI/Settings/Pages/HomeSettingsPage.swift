import SwiftUI
import TranscriptedCore

/// The Settings > Home (Meetings) page. This owns pure view assembly only:
/// the header (folded search, Import, Record), the titles opt-in line,
/// scan-warning and activity rows, and the day-grouped meeting cards (saved
/// and failed), one of
/// which can be open in place (saved and failed rows share the shell's one
/// open slot), with the open row's transcript reveal in the shell's
/// `MeetingsPageOpenState`. Days and times read through its own
/// `MeetingsPageClock`, refreshed at midnight and on time zone or locale
/// changes. It is where files get transcribed:
/// the header's Import and a drop anywhere on the page both feed the same
/// import queue as ⌘O (a meeting card's own Markdown dragged back onto the
/// page is ignored). Everything with side effects — delete/rename/copy/
/// retranscribe, the shared root alert, undo staging, and analytics — stays
/// in `TranscriptedSettingsView` (several pieces are pinned there by
/// `Tests/UIAutomationSurfaceContractTests.swift`) and arrives here as
/// injected values and closures, mirroring `StorageSettingsPage` /
/// `DictationsSettingsPage`.
struct HomeSettingsPage: View {
    @ObservedObject var homeViewModel: HomeViewModel
    @ObservedObject private var captureUndo = CaptureUndoManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isAudioDropTargeted = false
    /// Days and times: "Today" moves at midnight without a relaunch.
    @State private var clock = MeetingsPageClock.current()
    /// While search has keyboard focus, Esc belongs to it, not the open card.
    @State private var isSearchFocused = false
    /// The saved meeting the full page last drew, so a rename settling
    /// doesn't flash back to the list (`MeetingPagePresentation.resolve`).
    @State private var lastPagedMeeting: RecentMeetingItem?

    let attentionTitle: String?
    let meetingDaySections: [HomeDaySection<HomeMeetingListItem>]
    let homeCopiedRowID: String?
    let homeExpandedMeetingID: String?
    let homeExpandedMeetingPreview: HomeMeetingPreview?
    let voiceProcessingEnabled: Bool
    let micBoostHintsHiddenThrough: Date?
    let canRetryFailedMeetings: Bool
    let failedMeetingRetryUnavailableReason: String?
    let transcriptionActivity: HomeTranscriptionActivityPresentation?
    let transcriptionActivityIsCancellable: Bool
    let recordingElapsed: String?
    /// All-time totals from the Stats snapshot; nil until it has loaded.
    var libraryTotals: StatsLibraryTotals? = nil

    @Binding var homeFindIsVisible: Bool
    @Binding var homeMeetingSearchQuery: String
    let homeFindFieldFocusToken: Int
    /// The open row's transcript reveal; follows `homeExpandedMeetingID`
    /// and survives a rename (the shell owns it so Rename can carry it).
    @Binding var openState: MeetingsPageOpenState

    let onAttention: () -> Void
    let onToggleFind: () -> Void
    let onRetryScanWarning: () -> Void
    let onRevealScanWarning: () -> Void
    let onDismissScanWarning: () -> Void
    let onCancelActivity: () -> Void
    /// Expands a just-saved meeting in the list below (the working row's Open).
    let onOpenSavedMeeting: (URL) -> Void
    let onStartMeeting: () -> Void
    let onImportAudioFile: () -> Void
    /// Audio or video files dropped anywhere on the page. The app filters out
    /// unsupported files and waits for an active recording to stop.
    let onDropAudioFiles: ([URL]) -> Void
    let onLoadMoreMeetings: () -> Void
    let onOpenMeeting: (RecentMeetingItem) -> Void
    let onCopyMeeting: (RecentMeetingItem) -> Void
    /// `(targetID, stopsPlayback)`: Esc stops playback, clicking outside keeps it playing.
    let onCollapseMeetingExpansion: (String?, Bool) -> Void
    let knownPeople: [SpeakerNameChoice]
    let savedSpeakerIDs: Set<UUID>
    /// Pre-indexed lookup and monotonic version from `SpeakerPeopleSettingsViewModel`
    /// so cards resolve participants and diff in O(1).
    var knownPeopleByLowercasedName: [String: SpeakerNameChoice]? = nil
    var knownPeopleVersion: UInt64? = nil
    let onAssignMeetingSpeakers: (RecentMeetingItem, [HomeMeetingSpeakerAssignment], @escaping (Bool) -> Void) -> Void
    let meetingRowMenuItems: (RecentMeetingItem) -> [HomeRowMenuItem]
    /// Voices a meeting still has to name, and opening its "Who spoke?" card.
    let meetingVoicesToName: (RecentMeetingItem) -> Int
    let onWhoSpoke: (RecentMeetingItem) -> Void
    /// The inline "Who spoke?" for a card's "N voices to name"; nil sends
    /// `onWhoSpoke` instead. The closure closes the popover.
    var makeWhoSpokeSession: (RecentMeetingItem, @escaping @MainActor () -> Void) -> HomeMeetingWhoSpokeSession? = { _, _ in nil }
    /// Opens a failed meeting in place, or closes it (the shared open slot).
    let onToggleFailedMeeting: (MeetingSessionController.FailedMeetingItem) -> Void
    let onRetryFailedMeeting: (MeetingSessionController.FailedMeetingItem) -> Void
    let onRevealFailedMeetingAudio: (MeetingSessionController.FailedMeetingItem) -> Void
    let onClearFailedMeeting: (MeetingSessionController.FailedMeetingItem) -> Void
    let failedMeetingAudioAttachment: (MeetingSessionController.FailedMeetingItem) -> MeetingAudioAttachment?
    /// Dictation key hint and post-setup checklist surfaced on Meetings' empty state.
    let keyHint: TodayKeyHint
    let setupChecklist: TodaySetupChecklistState
    let onSetupStep: (TodaySetupStep) -> Void
    let onDismissSetup: () -> Void

    var body: some View {
        let pagedMeeting = pagedMeeting
        ScrollViewReader { proxy in
            Group {
                // A saved meeting opens as its own page in place of the list.
                if let pagedMeeting {
                    meetingPage(pagedMeeting)
                } else {
                    page
                }
            }
                .onChange(of: homeExpandedMeetingID, initial: true) { oldID, openID in
                    // Sync fallback when the shell hasn't already updated
                    // `openState` synchronously; a rename keeps the same card
                    // (no reset, no scroll).
                    let didSync = openState.sync(openID: openID)
                    if let returnRowID = MeetingPagePresentation.returnRowID(previousOpenID: oldID, newOpenID: openID) {
                        scrollListBack(to: returnRowID, proxy: proxy)
                    }
                    guard let openID else { return }
                    let isRename = oldID != nil && openState.renamedFromID == oldID
                    let isFreshOpen = didSync || (oldID != openID && !isRename)
                    if isFreshOpen {
                        if case .meeting = MeetingPagePresentation.route(openID: openID) {
                            scrollMeetingPageToTop(proxy: proxy)
                        } else {
                            scrollOpenRowIntoView(openID, proxy: proxy)
                        }
                    }
                }
                .onChange(of: pagedMeeting, initial: true) { _, meeting in
                    if let meeting { lastPagedMeeting = meeting }
                }
        }
        .background {
            CaptureUndoToastOverlay(
                offers: captureUndo.offers.filter { !DictationUndoID.isDictationUndoID($0.id) },
                manager: captureUndo
            )
        }
        .onAppear {
            clock = .current()
            // A titles download that was holding off gets another go. Here,
            // not on the line itself: the line is empty in some of those states.
            MeetingTitlesController.shared.resumeWaitingDownload()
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
    }

    /// The shell's top and bottom padding around every page
    /// (`TranscriptedSettingsView.detailColumn`).
    private static let shellVerticalPadding: CGFloat = 4 + 28

    private var page: some View {
        ZStack(alignment: .topLeading) {
            // Reaches the bottom of the visible page, so a drop below a short
            // list or the empty state still lands on the page.
            Color.clear
                .containerRelativeFrame(.vertical) { height, _ in
                    max(0, height - Self.shellVerticalPadding)
                }
                .accessibilityHidden(true)
            pageContent
        }
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            // A card dragged back onto the page carries its own Markdown;
            // that is not something to transcribe.
            let fileURLs = urls.filter { $0.isFileURL && $0.pathExtension.lowercased() != "md" }
            guard !fileURLs.isEmpty else { return false }
            onDropAudioFiles(fileURLs)
            return true
        } isTargeted: { targeted in
            isAudioDropTargeted = targeted
        }
        .overlay {
            if isAudioDropTargeted {
                HomeAudioDropTargetOverlay()
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.12), value: isAudioDropTargeted)
    }

    private var pageContent: some View {
        // Header slots: the folded search, then Import and Record. The status
        // line is the quiet count ("142 meetings · 61 hours", from the cached
        // Stats snapshot, not a read here) and the attention link when
        // something needs the person.
        PageScaffold(
            title: "Meetings",
            status: PageStatus.make(
                count: PageCountLine.meetings(showsEmptyState ? nil : libraryTotals),
                attention: attentionTitle
            ),
            onAttention: onAttention,
            attentionAutomationIdentifier: "transcripted.home.attention.link",
            search: {
                QuietHomeHeaderSearch(
                    searchQuery: $homeMeetingSearchQuery,
                    searchFocusToken: homeFindFieldFocusToken,
                    onSearchFocusChange: { isSearchFocused = $0 }
                )
            },
            actions: {
                QuietHomeHeaderActions(
                    onStartMeeting: onStartMeeting,
                    onImportAudioFile: onImportAudioFile
                )
            }
        ) {
            MeetingTitlesOptInLineView(hasMeetings: !meetingDaySections.isEmpty || isSearchingMeetings)

            if let warning = homeViewModel.scanWarning {
                HomeScanWarningCard(
                    model: warning,
                    onRetry: onRetryScanWarning,
                    onReveal: onRevealScanWarning,
                    onDismiss: onDismissScanWarning
                )
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -6)))
            }

            if let activity = transcriptionActivity {
                QuietWorkingRow(
                    title: activity.title,
                    status: activity.status,
                    progress: activity.progress,
                    symbolName: activity.symbolName,
                    tone: activity.tone,
                    onCancel: transcriptionActivityIsCancellable ? onCancelActivity : nil,
                    recordingElapsed: recordingElapsed,
                    // A failure says why right here instead of only "Needs
                    // attention"; working and saved rows stay one line.
                    detail: activity.tone == .caution ? activity.detail : nil,
                    onOpen: activity.transcriptURL.map { transcriptURL in
                        { onOpenSavedMeeting(transcriptURL) }
                    }
                )
                .transition(.opacity)
            }

            homeMeetingsListSection
        }
        // Only the working row coming and going moves the page; progress
        // ticks redraw its percent in place (`HomeMeetingSlotText`).
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: transcriptionActivity == nil)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: homeViewModel.scanWarning == nil)
    }

    /// True while the list draws "No meetings yet" (nothing saved, or the
    /// last meeting's delete is offering Undo). The count never sits on it.
    private var showsEmptyState: Bool {
        guard !isSearchingMeetings else { return false }
        return !meetingDaySections.contains { section in
            section.items.contains { item in
                if case .saved(let meeting) = item { return !captureUndo.isPending(meeting.id) }
                return true
            }
        }
    }

    private var isSearchingMeetings: Bool {
        HomeMeetingSearchPaging.isActive(query: homeMeetingSearchQuery, starredOnly: false)
    }

    /// A search, or a library folder that couldn't be read, shows the
    /// one-line empty message instead of the "No meetings yet" welcome and
    /// setup checklist: neither means there are no meetings.
    private var hidesEmptyMeetingsWelcome: Bool {
        isSearchingMeetings || homeViewModel.scanWarning != nil
    }

    private var meetingsEmptyMessage: String {
        // A pass over every meeting can take a moment on a big library;
        // don't claim "no matches" before it has looked.
        HomeCaptureListCopy.meetingsEmptyMessage(
            isSearching: isSearchingMeetings,
            starredOnly: false,
            query: homeMeetingSearchQuery,
            isSearchPassRunning: homeViewModel.isSearchingMeetings
        )
    }

    private var homeMeetingsListSection: some View {
        let sections = daySections
        let peopleLookup = knownPeopleByLowercasedName ?? Self.cachedPeopleLookup(for: knownPeople)
        return VStack(alignment: .leading, spacing: 0) {
            homeMeetingsList(sections: sections, peopleLookup: peopleLookup)
            if !hidesEmptyMeetingsWelcome && !homeViewModel.isLoading && sections.isEmpty && setupChecklist.isShown {
                TodaySetupChecklist(
                    state: setupChecklist,
                    onStep: onSetupStep,
                    onDismiss: onDismissSetup
                )
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.top, 4)
            }
        }
    }

    private func homeMeetingsList(
        sections: [HomeDaySection<MeetingsPageDayRow<HomeMeetingListItem>>],
        peopleLookup: [String: SpeakerNameChoice]
    ) -> some View {
        HomeCaptureListSection(
            sections: sections,
            emptyMessage: meetingsEmptyMessage,
            emptyState: hidesEmptyMeetingsWelcome ? nil : EmptyState(
                symbolName: "waveform",
                title: "No meetings yet",
                message: "Record a call, or drop in a recording to transcribe it. Transcripts land here, with each speaker labeled.",
                primary: EmptyState.Action(
                    title: "Record a meeting",
                    automationIdentifier: "transcripted.home.meetings.empty.start",
                    perform: onStartMeeting
                ),
                secondary: EmptyState.Action(
                    title: HomeCaptureListCopy.EmptyMeetingsImportAction.title,
                    automationIdentifier: HomeCaptureListCopy.EmptyMeetingsImportAction.automationIdentifier,
                    perform: onImportAudioFile
                ),
                keyHint: keyHint,
                keyHintAutomationIdentifier: "transcripted.home.meetings.empty.key-hint"
            ),
            // A background refresh of the recent slice shouldn't hide search
            // results behind a spinner.
            isLoading: isSearchingMeetings ? false : homeViewModel.isLoading,
            isLoadingMore: isSearchingMeetings
                ? homeViewModel.isSearchingMeetings && homeViewModel.canLoadMoreMeetingSearchResults
                : homeViewModel.isLoadingMore,
            canLoadMore: isSearchingMeetings
                ? homeViewModel.canLoadMoreMeetingSearchResults
                : homeViewModel.canLoadMoreMeetings,
            getID: { AnyHashable($0.item.id) },
            onLoadMore: onLoadMoreMeetings,
            // Every row is its own matte card; spacing comes from the card.
            showsRowDividers: false,
            headerStyle: .label
        ) { row in
            homeMeetingListRow(row.item, dayHeader: row.dayHeader, peopleLookup: peopleLookup)
        }
    }

    /// The rows regrouped with the page's clock, each carrying its header.
    private var daySections: [HomeDaySection<MeetingsPageDayRow<HomeMeetingListItem>>] {
        HomeMeetingCardPresentation.daySections(
            Array(meetingDaySections.lazy.flatMap(\.items).filter { item in
                if case .saved(let meeting) = item {
                    return !captureUndo.isPending(meeting.id)
                }
                return true
            }),
            date: \.date,
            clock: clock
        )
    }

    /// One-entry fallback cache when a caller passes `knownPeople` without a
    /// pre-indexed dictionary (keeps a strong reference to `source` so its
    /// COW buffer address cannot be reused by a different array).
    @MainActor private static var cachedLookupSource: [SpeakerNameChoice] = []
    @MainActor private static var cachedLookupValue: [String: SpeakerNameChoice] = [:]

    @MainActor
    private static func cachedPeopleLookup(for people: [SpeakerNameChoice]) -> [String: SpeakerNameChoice] {
        let sameStorage = people.count == cachedLookupSource.count && people.withUnsafeBufferPointer { lhs in
            cachedLookupSource.withUnsafeBufferPointer { rhs in
                lhs.baseAddress == rhs.baseAddress
            }
        }
        if sameStorage { return cachedLookupValue }
        let built = HomeMeetingPerson.indexByLowercasedName(people)
        cachedLookupSource = people
        cachedLookupValue = built
        return built
    }

    @ViewBuilder
    private func homeMeetingListRow(
        _ item: HomeMeetingListItem,
        dayHeader: String,
        peopleLookup: [String: SpeakerNameChoice]
    ) -> some View {
        switch item {
        case .saved(let meeting):
            let isExpanded = openState.isOpen(meeting.id, expandedID: homeExpandedMeetingID)
            QuietMeetingCardRow(card: QuietMeetingCard(
                item: meeting,
                dayHeader: dayHeader,
                clock: clock,
                isExpanded: isExpanded,
                // The preview belongs to the open meeting (under its new
                // path while a rename settles).
                preview: isExpanded && homeExpandedMeetingPreview?.id == homeExpandedMeetingID ? homeExpandedMeetingPreview : nil,
                isCopied: homeCopiedRowID == meeting.id,
                menuItems: meetingRowMenuItems(meeting),
                showsMicBoostHint: RecentMeetingMicBoostHintPolicy.shouldOfferEnableAction(
                    audioHealth: meeting.audioHealth,
                    meetingDate: meeting.date,
                    voiceProcessingPreferenceEnabled: voiceProcessingEnabled,
                    hintsHiddenThrough: micBoostHintsHiddenThrough
                ),
                voicesToName: meetingVoicesToName(meeting),
                isTranscriptShown: openState.isTranscriptShown(for: meeting.id),
                showsAllLines: openState.showsAllLines(for: meeting.id),
                // Closed cards don't mount the Esc shortcut; keep their value
                // constant so focusing Search doesn't invalidate all 300 cards.
                escapeClosesCard: isExpanded ? !isSearchFocused : true,
                knownPeople: knownPeople,
                savedSpeakerIDs: savedSpeakerIDs,
                knownPeopleByLowercasedName: peopleLookup,
                knownPeopleVersion: knownPeopleVersion,
                onToggleExpanded: { onOpenMeeting(meeting) },
                onCollapse: { onCollapseMeetingExpansion(meeting.id, true) },
                onOutsideCollapse: { onCollapseMeetingExpansion(meeting.id, false) },
                onCopy: { onCopyMeeting(meeting) },
                onWhoSpoke: { onWhoSpoke(meeting) },
                makeWhoSpokeSession: { onClose in makeWhoSpokeSession(meeting, onClose) },
                onToggleTranscript: {
                    // Read live: an unchanged card keeps this closure across renders.
                    withAnimation(AccessibilityDisplayPolicy.reduceMotion ? nil : .easeOut(duration: 0.2)) { openState.toggleTranscript() }
                },
                onShowAllLines: { openState.showAllLines() },
                onAssignSpeakers: { assignments, completion in
                    onAssignMeetingSpeakers(meeting, assignments, completion)
                }
            ))
            .equatable()
        case .failed(let failedMeeting):
            let failedOpen = homeExpandedMeetingID == MeetingsPageOpenState.failedMeetingKey(failedMeeting.id)
            HomeFailedMeetingInlineRow(
                item: failedMeeting,
                canRetry: canRetryFailedMeetings,
                retryUnavailableReason: failedMeetingRetryUnavailableReason,
                onRetry: { onRetryFailedMeeting(failedMeeting) },
                onRevealAudio: { onRevealFailedMeetingAudio(failedMeeting) },
                onClear: { onClearFailedMeeting(failedMeeting) },
                audioAttachment: failedMeetingAudioAttachment(failedMeeting),
                isOpen: failedOpen,
                dayHeader: dayHeader,
                clock: clock,
                escapeClosesCard: failedOpen ? !isSearchFocused : true,
                onToggleOpen: { onToggleFailedMeeting(failedMeeting) },
                onCollapse: { onCollapseMeetingExpansion(MeetingsPageOpenState.failedMeetingKey(failedMeeting.id), true) },
                onOutsideCollapse: { onCollapseMeetingExpansion(MeetingsPageOpenState.failedMeetingKey(failedMeeting.id), false) }
            )
        }
    }
}

extension HomeSettingsPage {
    fileprivate static let meetingPageTopID = "transcripted.home.meeting-page.top"

    /// The saved meeting whose page Meetings shows, or nil for the list.
    fileprivate var pagedMeeting: RecentMeetingItem? {
        guard case .meeting(let openID) = MeetingPagePresentation.route(openID: homeExpandedMeetingID) else { return nil }
        let listed: [RecentMeetingItem] = meetingDaySections.lazy.flatMap(\.items).compactMap { item in
            guard case .saved(let meeting) = item, !captureUndo.isPending(meeting.id) else { return nil }
            return meeting
        }
        return MeetingPagePresentation.resolve(
            openID: openID,
            renamedFromID: openState.renamedFromID,
            listed: listed,
            lastShown: lastPagedMeeting.flatMap { captureUndo.isPending($0.id) ? nil : $0 },
            id: \.id
        )
    }

    @ViewBuilder
    fileprivate func meetingPage(_ meeting: RecentMeetingItem) -> some View {
        MeetingPage(
            item: meeting,
            clock: clock,
            preview: homeExpandedMeetingPreview?.id == homeExpandedMeetingID ? homeExpandedMeetingPreview : nil,
            isCopied: homeCopiedRowID == meeting.id,
            menuItems: meetingRowMenuItems(meeting),
            showsMicBoostHint: RecentMeetingMicBoostHintPolicy.shouldOfferEnableAction(
                audioHealth: meeting.audioHealth,
                meetingDate: meeting.date,
                voiceProcessingPreferenceEnabled: voiceProcessingEnabled,
                hintsHiddenThrough: micBoostHintsHiddenThrough
            ),
            voicesToName: meetingVoicesToName(meeting),
            knownPeople: knownPeople,
            savedSpeakerIDs: savedSpeakerIDs,
            knownPeopleByLowercasedName: knownPeopleByLowercasedName,
            knownPeopleVersion: knownPeopleVersion,
            onBack: { onCollapseMeetingExpansion(homeExpandedMeetingID, false) },
            onEscape: { onCollapseMeetingExpansion(homeExpandedMeetingID, true) },
            onCopy: { onCopyMeeting(meeting) },
            onWhoSpoke: { onWhoSpoke(meeting) },
            makeWhoSpokeSession: { onClose in makeWhoSpokeSession(meeting, onClose) },
            onAssignSpeakers: { assignments, completion in
                onAssignMeetingSpeakers(meeting, assignments, completion)
            }
        )
        .id(Self.meetingPageTopID)
    }

    /// A meeting page starts at its top, wherever the list was scrolled.
    fileprivate func scrollMeetingPageToTop(proxy: ScrollViewProxy) {
        Task { @MainActor in
            await Task.yield()
            proxy.scrollTo(Self.meetingPageTopID, anchor: .top)
        }
    }

    /// Back from a meeting page: the list comes back at that meeting's row.
    fileprivate func scrollListBack(to openID: String, proxy: ScrollViewProxy) {
        guard let rowID = listRowID(forOpenID: openID) else { return }
        Task { @MainActor in
            await Task.yield()
            proxy.scrollTo(AnyHashable(rowID), anchor: .center)
        }
    }

    /// Once a row opens, scroll just enough to show the opened card (the
    /// mockup's `scrollIntoView` nearest), after the open animation.
    fileprivate func scrollOpenRowIntoView(_ openID: String, proxy: ScrollViewProxy) {
        guard let rowID = listRowID(forOpenID: openID) else { return }
        let reduceMotion = reduceMotion
        Task { @MainActor in
            if !reduceMotion { try? await Task.sleep(nanoseconds: 240_000_000) }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                proxy.scrollTo(AnyHashable(rowID), anchor: nil)
            }
        }
    }

    /// The list's id (`HomeMeetingListItem.id`) for the shell's open id.
    private func listRowID(forOpenID openID: String) -> String? {
        meetingDaySections.lazy.flatMap(\.items).first { item in
            switch item {
            case .saved(let meeting): return meeting.id == openID
            case .failed(let failed): return MeetingsPageOpenState.failedMeetingKey(failed.id) == openID
            }
        }?.id
    }
}

/// Shown over Meetings while files are dragged over it.
private struct HomeAudioDropTargetOverlay: View {
    var body: some View {
        RoundedRectangle(cornerRadius: LibraryTokens.radiusRaised, style: .continuous)
            .strokeBorder(DesignTokens.hairlineStrong, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
            .background(
                RoundedRectangle(cornerRadius: LibraryTokens.radiusRaised, style: .continuous)
                    .fill(DesignTokens.fill)
            )
            .overlay {
                VStack(spacing: 6) {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 22, weight: .regular))
                    Text("Drop to transcribe")
                        .font(TextRole.heading.font())
                }
                .foregroundStyle(LibraryTokens.ink)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // On a long list the overlay runs past the window; keep the
                // words in the middle of the part that's on screen.
                .visualEffect { content, proxy in
                    content.offset(y: Self.visibleCenterOffset(
                        height: proxy.size.height,
                        visible: proxy.bounds(of: .scrollView)
                    ))
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    /// How far to move centered content so it sits in the middle of the part
    /// of a `height`-tall view that `visible` (the scroll view's bounds in the
    /// view's own space) shows. No move when nothing is known or shown.
    nonisolated static func visibleCenterOffset(height: CGFloat, visible: CGRect?) -> CGFloat {
        guard let visible else { return 0 }
        let top = max(0, visible.minY)
        let bottom = min(height, visible.maxY)
        guard bottom > top else { return 0 }
        return (top + bottom) / 2 - height / 2
    }
}
