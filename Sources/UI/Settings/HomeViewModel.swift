import SwiftUI
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

// MARK: - View model

@MainActor
final class HomeViewModel: ObservableObject {
    @Published private(set) var dictationDaySections: [HomeDaySection<SavedDictationEntry>] = []
    @Published private(set) var meetingDaySections: [HomeDaySection<RecentMeetingItem>] = []
    @Published private(set) var todayDictationCount: Int = 0
    @Published private(set) var todayMeetingCount: Int = 0
    @Published private(set) var isLoading: Bool = false
    @Published private(set) var isLoadingMore: Bool = false
    @Published private(set) var canLoadMoreDictations: Bool = false
    @Published private(set) var canLoadMoreMeetings: Bool = false
    /// Set when the meetings-folder scan hits a damaged/broken path. Drives the
    /// Home warning card. `nil` for the normal empty/loaded state.
    @Published private(set) var scanWarning: HomeScanWarningCardModel?
    /// Matches across every saved meeting for the Home search box. `nil` while
    /// no search is active, or before the first search pass for a query lands
    /// (the view keeps filtering the loaded slice until then).
    @Published private(set) var meetingSearchResults: [RecentMeetingItem]?
    @Published private(set) var isSearchingMeetings: Bool = false
    @Published private(set) var canLoadMoreMeetingSearchResults: Bool = false

    // Once the user dismisses the warning we stay quiet until they explicitly
    // retry or re-enter Home (`refresh()`), so a silent background reload does
    // not keep re-raising the same card they just cleared.
    private var scanWarningDismissed = false
    // Only a cold load (nothing on screen yet) shows the Loading row. Later
    // refreshes (re-entering Home, a rename, Retry) revalidate in place so
    // the list never blanks to a spinner and back.
    private var hasLoadedOnce = false

    private var refreshTask: Task<Void, Never>?
    private var refreshState = CoalescedRefreshState(isEnabled: false)
    private var pendingLoadIsInitial = false
    private var pendingLoadIsSilent = true
    private var refreshGeneration = SupersessionEpoch()
    private var dictationLimit = 10
    private var meetingLimit = 10
    private var didTrackActivationReturnProxy = false
    private var captureRefreshObserver: HomeCaptureRefreshObserver?

    private var meetingSearchQuery = ""
    private var meetingSearchStarredOnly = false
    private var meetingSearchLimit = HomeMeetingSearchPaging.pageSize
    private var meetingSearchIndex: HomeMeetingSearchIndex?
    private var meetingSearchIndexIsStale = true
    private var meetingSearchTask: Task<Void, Never>?
    private var meetingSearchGeneration = SupersessionEpoch()

    typealias SnapshotLoader = @Sendable (Int, Int, URL?) async -> RecentCaptureSnapshot
    typealias ActivationTracker = @MainActor (ActivationTelemetry.ArtifactKind, Date, ActivationTelemetry.Surface, Int) -> Bool
    private let snapshotLoader: SnapshotLoader
    private let activationTracker: ActivationTracker
    private var meetingReveal: (token: Int, url: URL)?

    init(
        snapshotLoader: @escaping SnapshotLoader = { dictations, meetings, target in
            await RecentCaptureLoader.load(dictationLimit: dictations, meetingLimit: meetings,
                                           dictationCountScope: .todayOnly, throughTranscriptURL: target)
        },
        activationTracker: @escaping ActivationTracker = { kind, date, surface, count in
            let tracked = ActivationTelemetry.trackReturnProxyIfEligible(
                priorArtifactKind: kind, priorArtifactDate: date, surface: surface)
            if tracked {
                ActivationTelemetry.trackHabitLoopAction(
                    actionKind: count >= 2 ? .returnAfterSecondArtifact : .returnAfterFirstArtifact,
                    surface: surface, artifactKind: kind, artifactDate: date, artifactCount: count)
            }
            return tracked
        },
        notificationCenter: NotificationCenter = .default
    ) {
        self.snapshotLoader = snapshotLoader
        self.activationTracker = activationTracker
        // Background post-save work (WAV->M4A recompression, transcript rename)
        // rewrites the files whose URLs this cache resolved at scan time. Re-resolve
        // from disk whenever that happens so cached transcript/audio URLs never
        // outlive the real files. The broadcaster is already debounced.
        captureRefreshObserver = HomeCaptureRefreshObserver(notificationCenter: notificationCenter) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAfterCaptureArtifactsChanged()
            }
        }
    }

    func setShown(_ shown: Bool) {
        let revealed = shown && !refreshState.isEnabled
        if !shown && refreshState.isEnabled { meetingReveal = nil }
        refreshState.isEnabled = shown
        // A change held while Home was hidden reads now. The view's reveal
        // refresh can be throttled, so it can't be the only thing that starts
        // it, and nothing claims a load is running unless one starts. Start it
        // one main-actor turn later: the reveal usually calls `refresh()` in
        // this same turn, and that load already covers the held change, so
        // starting both would scan the library twice in a row.
        if revealed {
            Task { @MainActor [weak self] in
                guard let self, self.refreshState.startPending() else { return }
                self.startCurrentLimitsLoad()
            }
        }
        if !shown {
            meetingSearchTask?.cancel()
            meetingSearchGeneration.invalidate()
            isSearchingMeetings = false
        }
    }

    /// Retain intent before presentation, then read once through the target.
    /// Subsequent explicit artifact refreshes may retry a just-saved meeting.
    func requestMeetingReveal(at transcriptURL: URL, token: Int) {
        meetingReveal = (token, transcriptURL)
        loadCurrentLimits(isInitialLoad: false, isSilent: true)
    }

    func finishMeetingReveal(token: Int) {
        guard meetingReveal?.token == token else { return }
        meetingReveal = nil
    }

    /// Silent re-resolution of the currently visible captures after the on-disk
    /// artifacts changed underneath the cache. Keeps the current paging window and
    /// avoids flipping the loading spinners so a passive background refresh does
    /// not flash the UI.
    func refreshAfterCaptureArtifactsChanged() {
        loadCurrentLimits(isInitialLoad: false, isSilent: true)
        invalidateMeetingSearchIndex()
    }

    // Settings Home must open instantly, even for users with thousands of dictations.
    // Keep the dashboard to a small recent slice and leave deep history to the dedicated pages/files.
    private let initialDictationLimit = 10
    private let initialMeetingLimit = 10

    func refresh() {
        dictationLimit = initialDictationLimit
        meetingLimit = initialMeetingLimit
        scanWarningDismissed = false
        if !hasLoadedOnce { isLoading = true }
        loadCurrentLimits(isInitialLoad: true, isSilent: hasLoadedOnce)
        invalidateMeetingSearchIndex()
    }

    /// Retry from the scan warning card: clear the dismissed latch and reload
    /// from disk so a fixed path clears the card on its own.
    func retryScan() {
        refresh()
    }

    func dismissScanWarning() {
        scanWarning = nil
        scanWarningDismissed = true
    }

    func loadMoreDictations() {
        guard !isLoading, !isLoadingMore, canLoadMoreDictations else { return }
        dictationLimit += initialDictationLimit
        loadMoreAtCurrentLimits()
    }

    func loadMoreMeetings() {
        guard !isLoading, !isLoadingMore, canLoadMoreMeetings else { return }
        meetingLimit += initialMeetingLimit
        loadMoreAtCurrentLimits()
    }

    /// A load already running (a background refresh) holds this page as its
    /// trailing read. Mark it loading now anyway, so a second click before
    /// that read starts can't add another page.
    private func loadMoreAtCurrentLimits() {
        loadCurrentLimits(isInitialLoad: false)
        if refreshState.isEnabled {
            isLoadingMore = true
        }
    }

    // MARK: - Meetings search

    /// Search every saved meeting, not just the loaded slice. Called on each
    /// edit of the Home search box and each flip of the Starred filter;
    /// typing is debounced, and the index is built once and then reused until
    /// captures change on disk.
    func updateMeetingSearch(query: String, starredOnly: Bool = false) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != meetingSearchQuery || starredOnly != meetingSearchStarredOnly else { return }
        meetingSearchQuery = trimmed
        meetingSearchStarredOnly = starredOnly
        meetingSearchLimit = HomeMeetingSearchPaging.pageSize
        // Keep the previous results on screen until this query's pass lands:
        // the view re-applies the current query to them, so they can't show a
        // non-match, and clearing them would flash the list on every pause.
        // An emptied query clears them in `runMeetingSearch`. Their Load more
        // belongs to the old query, though.
        canLoadMoreMeetingSearchResults = false
        runMeetingSearch(debounce: true)
    }

    func loadMoreMeetingSearchResults() {
        guard isMeetingSearchActive, !isSearchingMeetings, canLoadMoreMeetingSearchResults else { return }
        meetingSearchLimit += HomeMeetingSearchPaging.pageSize
        runMeetingSearch(debounce: false)
    }

    /// Captures changed on disk (or Home was re-entered). Rebuild lazily: right
    /// away if a search is showing, otherwise on the next search.
    private func invalidateMeetingSearchIndex() {
        meetingSearchIndexIsStale = true
        if refreshState.isEnabled, isMeetingSearchActive {
            runMeetingSearch(debounce: false)
        }
    }

    private var isMeetingSearchActive: Bool {
        HomeMeetingSearchPaging.isActive(query: meetingSearchQuery, starredOnly: meetingSearchStarredOnly)
    }

    private func runMeetingSearch(debounce: Bool) {
        meetingSearchTask?.cancel()
        let query = meetingSearchQuery
        let starredOnly = meetingSearchStarredOnly
        guard isMeetingSearchActive else {
            meetingSearchTask = nil
            meetingSearchGeneration.invalidate()
            meetingSearchResults = nil
            isSearchingMeetings = false
            canLoadMoreMeetingSearchResults = false
            return
        }

        guard refreshState.isEnabled else { return }
        let generation = meetingSearchGeneration.begin()
        let limit = meetingSearchLimit
        let existingIndex = meetingSearchIndex
        // A new day makes the cached "Today"/"Yesterday" words wrong.
        let needsRebuild = meetingSearchIndexIsStale
            || existingIndex == nil
            || existingIndex?.isCurrent() == false
        isSearchingMeetings = true

        meetingSearchTask = Task { @MainActor in
            if debounce {
                try? await Task.sleep(nanoseconds: HomeMeetingSearchPaging.debounceNanoseconds)
                guard !Task.isCancelled else { return }
            }

            let work = Task.detached(priority: .userInitiated) { () -> (HomeMeetingSearchIndex, HomeMeetingSearchIndex.SearchResult)? in
                let index: HomeMeetingSearchIndex
                if !needsRebuild, let existingIndex {
                    index = existingIndex
                } else {
                    guard let scanned = RecentMeetingsScanner.loadSearchIndex(
                        previous: existingIndex?.scannedEntriesByPath ?? [:]
                    ) else { return nil }
                    index = HomeMeetingSearchIndex(scanned: scanned, previous: existingIndex)
                }
                guard !Task.isCancelled else { return nil }
                let found = index.search(query: query, limit: limit, starredOnly: starredOnly)
                let attachments = MeetingAudioArchiveResolver.attachments(
                    forTranscripts: found.items.map(\.transcriptURL)
                )
                let withAudio = zip(found.items, attachments).map { item, attachment in
                    item.withAudio(attachment)
                }
                guard !Task.isCancelled else { return nil }
                return (index, HomeMeetingSearchIndex.SearchResult(items: withAudio, hasMore: found.hasMore))
            }
            let outcome = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }

            guard !Task.isCancelled,
                  let outcome,
                  self.meetingSearchGeneration.finishIfCurrent(generation) else {
                return
            }
            self.meetingSearchIndex = outcome.0
            if needsRebuild {
                self.meetingSearchIndexIsStale = false
            }
            self.meetingSearchResults = outcome.1.items
            self.canLoadMoreMeetingSearchResults = outcome.1.hasMore
            self.isSearchingMeetings = false
        }
    }

    private func loadCurrentLimits(isInitialLoad: Bool, isSilent: Bool = false) {
        pendingLoadIsInitial = pendingLoadIsInitial || isInitialLoad
        pendingLoadIsSilent = pendingLoadIsSilent && isSilent
        guard refreshState.request() else { return }
        startCurrentLimitsLoad()
    }

    private func startCurrentLimitsLoad() {
        let generation = refreshGeneration.begin()
        isLoading = pendingLoadIsInitial && !pendingLoadIsSilent
        isLoadingMore = !pendingLoadIsInitial && !pendingLoadIsSilent
        pendingLoadIsInitial = false
        pendingLoadIsSilent = true
        let requestedDictationLimit = dictationLimit
        let requestedMeetingLimit = meetingLimit
        let requestedReveal = meetingReveal
        refreshTask = Task { @MainActor in
            let snapshot = await snapshotLoader(
                requestedDictationLimit + 1, requestedMeetingLimit + 1, requestedReveal?.url
            )
            defer {
                self.refreshTask = nil
                if self.refreshState.finished() { self.startCurrentLimitsLoad() }
            }
            guard !Task.isCancelled, self.refreshGeneration.finishIfCurrent(generation) else {
                return
            }
            self.scanWarning = self.scanWarningDismissed
                ? nil
                : HomeScanWarningPolicy.card(for: snapshot.meetingScanDiagnosis)
            let visibleDictations = Array(snapshot.dictations.prefix(requestedDictationLimit))
            var visibleMeetingLimit = requestedMeetingLimit
            if refreshState.isEnabled, let requestedReveal,
               meetingReveal?.token == requestedReveal.token,
               let minimum = snapshot.meetingRevealMinimumCount {
                visibleMeetingLimit = max(visibleMeetingLimit, minimum)
                // Commit before publishing: the subscriber may finish the request.
                meetingLimit = max(meetingLimit, visibleMeetingLimit)
            }
            let visibleMeetings = Array(snapshot.meetings.prefix(visibleMeetingLimit))
            let calendar = Calendar.current
            self.todayDictationCount = snapshot.todayDictationCount ?? 0
            self.todayMeetingCount = visibleMeetings.lazy.filter { calendar.isDateInToday($0.listDate) }.count
            self.dictationDaySections = Self.groupByDay(visibleDictations, dateForItem: \.createdAt)
            self.meetingDaySections = Self.groupByDay(visibleMeetings, dateForItem: \.listDate)
            self.canLoadMoreDictations = snapshot.dictations.count > requestedDictationLimit
            self.canLoadMoreMeetings = snapshot.meetings.count > visibleMeetingLimit
            self.trackActivationReturnProxyIfNeeded(
                dictations: visibleDictations,
                meetings: visibleMeetings
            )
            self.hasLoadedOnce = true
            self.isLoading = false
            self.isLoadingMore = false
        }
    }

    func cancel() {
        meetingReveal = nil
        setShown(false)
        refreshTask?.cancel()
        refreshTask = nil
        refreshGeneration.invalidate()
        isLoading = false
        isLoadingMore = false
        // Forget the query too: the view re-sends it on appear, and a stale
        // query here would swallow that call as "unchanged".
        meetingSearchQuery = ""
        meetingSearchStarredOnly = false
        runMeetingSearch(debounce: false)
    }

    // MARK: - Helpers

    static func groupByDay<Item>(
        _ items: [Item],
        dateForItem: (Item) -> Date
    ) -> [HomeDaySection<Item>] {
        let calendar = Calendar.current
        var buckets: [(day: Date, items: [Item])] = []
        var bucketIndexByDay: [Date: Int] = [:]

        for item in items {
            let day = calendar.startOfDay(for: dateForItem(item))
            if let lastIndex = buckets.indices.last, buckets[lastIndex].day == day {
                buckets[lastIndex].items.append(item)
            } else if let existing = bucketIndexByDay[day] {
                buckets[existing].items.append(item)
            } else {
                bucketIndexByDay[day] = buckets.count
                buckets.append((day: day, items: [item]))
            }
        }

        return buckets.map { bucket in
            HomeDaySection(day: bucket.day, label: dayLabel(for: bucket.day), items: bucket.items)
        }
    }

    private static func dayLabel(for day: Date) -> String {
        HomeDaySectionLabel.label(for: day)
    }

    private func trackActivationReturnProxyIfNeeded(
        dictations: [SavedDictationEntry],
        meetings: [RecentMeetingItem]
    ) {
        let dictationCandidates = dictations.map { entry in
            (kind: ActivationTelemetry.ArtifactKind.dictation, date: entry.createdAt)
        }
        let meetingCandidates = meetings.map { item in
            (kind: ActivationTelemetry.ArtifactKind.meeting, date: item.date)
        }
        trackActivationReturnProxyIfNeeded(candidates: dictationCandidates + meetingCandidates, surface: .home)
    }

    /// Stats (`.today`) reports the return signal through the same
    /// once-per-window latch as Meetings, so opening Stats directly still
    /// counts without double-counting when navigating between pages.
    /// Opt-in Writing entries stay out: writing capture never feeds analytics.
    func trackActivationReturnProxyIfNeeded(todayRecent: [TodayRecentItem]) {
        let candidates = todayRecent.compactMap { item -> (kind: ActivationTelemetry.ArtifactKind, date: Date)? in
            switch item.kind {
            case .meeting: return (kind: .meeting, date: item.date)
            case .dictation: return (kind: .dictation, date: item.date)
            case .writing: return nil
            }
        }
        trackActivationReturnProxyIfNeeded(candidates: candidates, surface: .today)
    }

    private func trackActivationReturnProxyIfNeeded(
        candidates: [(kind: ActivationTelemetry.ArtifactKind, date: Date)],
        surface: ActivationTelemetry.Surface
    ) {
        guard !didTrackActivationReturnProxy else { return }
        guard let latest = candidates.max(by: { $0.date < $1.date }) else {
            return
        }

        didTrackActivationReturnProxy = activationTracker(latest.kind, latest.date, surface, candidates.count)
    }

}
