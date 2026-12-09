import Foundation

/// All-time counts the Meetings and Dictations headers quote ("142 meetings
/// · 61 hours", "38 dictations").
struct StatsLibraryTotals: Equatable, Sendable {
    let meetings: Int
    /// Summed length of the meetings that have a recorded length.
    let meetingSeconds: Int
    let dictations: Int

    static let empty = StatsLibraryTotals(meetings: 0, meetingSeconds: 0, dictations: 0)
}

/// What one library read counted: each meeting by its id (the transcript
/// path, `RecentMeetingItem.id`) with its length, plus the dictation entries.
/// Keeping meetings by id lets the header leave out a meeting whose delete is
/// still waiting on Undo, so the count matches the list under it.
struct LibraryTotalsTally: Equatable, Sendable {
    /// Seconds per counted meeting; 0 when it has no recorded length.
    let meetingSecondsByID: [String: Int]
    let dictations: Int

    static let empty = LibraryTotalsTally(meetingSecondsByID: [:], dictations: 0)

    /// Same rules as Stats: a meeting stamped later than `now` (clock skew, a
    /// bad import) and a dictation day after today don't count yet.
    static func make(
        meetings: [(id: String, fact: TodayMeetingFact)],
        dictationDays: [TodayDictationDayFact],
        now: Date,
        calendar: Calendar
    ) -> LibraryTotalsTally {
        var seconds: [String: Int] = [:]
        seconds.reserveCapacity(meetings.count)
        for (id, fact) in meetings {
            guard (fact.recordedAt?.instant ?? fact.date) <= now else { continue }
            seconds[id] = max(0, fact.durationSeconds ?? 0)
        }
        let today = calendar.startOfDay(for: now)
        var dictations = 0
        for fact in dictationDays where fact.entries > 0 {
            guard calendar.startOfDay(for: fact.day) <= today else { continue }
            dictations += fact.entries
        }
        return LibraryTotalsTally(meetingSecondsByID: seconds, dictations: dictations)
    }

    /// The totals with `pendingMeetingIDs` left out (deletes still offering
    /// Undo). An id the last read didn't count is ignored, so a read that
    /// already saw the file gone never subtracts it twice.
    func totals(excludingMeetingIDs pendingMeetingIDs: Set<String> = []) -> StatsLibraryTotals {
        var meetings = meetingSecondsByID.count
        var seconds = meetingSecondsByID.values.reduce(0, +)
        for id in pendingMeetingIDs {
            guard let length = meetingSecondsByID[id] else { continue }
            meetings -= 1
            seconds -= length
        }
        return StatsLibraryTotals(meetings: meetings, meetingSeconds: seconds, dictations: dictations)
    }
}

/// One finished read: the tally and the meeting index the next read reuses.
struct LibraryTotalsScan: Sendable {
    let tally: LibraryTotalsTally
    let meetingIndex: [String: RecentMeetingIndexEntry]
}

/// The Meetings and Dictations header counts. It reads only what the counts
/// need (meeting metadata and dictation day counts, never Writing), off the
/// main actor, and only when it is shown and the library changed since its
/// last read: a page switch, an app activation or a Writing save costs
/// nothing. Stats keeps its own snapshot (`TodayViewModel`).
@MainActor
final class LibraryTotalsModel: ObservableObject {
    /// Reads the library; `previous` is the last read's meeting index, so
    /// unchanged transcripts need no content read. Nil when the read failed.
    typealias Loader = @Sendable (_ previous: [String: RecentMeetingIndexEntry]) -> LibraryTotalsScan?

    /// Nil until the first read finishes (the header shows no count then).
    @Published private(set) var tally: LibraryTotalsTally?

    private let loader: Loader
    private var isShown = false
    private var isDirty = true
    private var loadTask: Task<Void, Never>?
    private var generation = 0
    private var previousMeetingIndex: [String: RecentMeetingIndexEntry] = [:]
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    private let notificationCenter: NotificationCenter

    init(loader: @escaping Loader, notificationCenter: NotificationCenter = .default) {
        self.loader = loader
        self.notificationCenter = notificationCenter
        // Library changes mark the counts stale even while hidden; the read
        // waits until a page that shows them is on screen.
        for name in [Notification.Name.meetingCaptureArtifactsDidChange, .dictationTranscriptDidSave] {
            observers.append(notificationCenter.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                Task { @MainActor in self?.noteLibraryChange() }
            })
        }
    }

    deinit {
        for observer in observers { notificationCenter.removeObserver(observer) }
    }

    /// The totals for the header, leaving out meetings whose delete is still
    /// offering Undo (the list already hides them).
    func totals(excludingMeetingIDs pendingMeetingIDs: Set<String>) -> StatsLibraryTotals? {
        tally?.totals(excludingMeetingIDs: pendingMeetingIDs)
    }

    /// Meetings or Dictations is on screen (or not). Showing reads only when
    /// the library changed since the last read.
    func setShown(_ shown: Bool) {
        isShown = shown
        if shown { loadIfNeeded() }
    }

    /// A capture was saved, deleted, restored or rewritten.
    func noteLibraryChange() {
        isDirty = true
        if isShown { loadIfNeeded() }
    }

    /// The capture library moved: the old counts belong to another folder,
    /// so drop them (no count until the new folder is read).
    func libraryDidMove() {
        generation += 1
        loadTask = nil
        previousMeetingIndex = [:]
        tally = nil
        noteLibraryChange()
    }

    /// Waits until no read is running. For tests.
    func settle() async {
        while let task = loadTask { await task.value }
    }

    private func loadIfNeeded() {
        guard isDirty, loadTask == nil else { return }
        isDirty = false
        generation += 1
        let current = generation
        let previous = previousMeetingIndex
        let loader = self.loader
        loadTask = Task { @MainActor [weak self] in
            let scan = await Task.detached(priority: .utility) { loader(previous) }.value
            guard let self, current == self.generation else { return }
            self.loadTask = nil
            guard let scan else {
                // Try again on the next show or change, not in a loop.
                self.isDirty = true
                return
            }
            self.previousMeetingIndex = scan.meetingIndex
            if self.tally != scan.tally { self.tally = scan.tally }
            // A change that landed during the read gets one more read.
            if self.isDirty && self.isShown { self.loadIfNeeded() }
        }
    }
}

extension LibraryTotalsModel {
    /// The app's library read: meeting metadata (the incremental Stats index,
    /// no speaker details) and cached dictation day counts. No Writing.
    nonisolated static func scanLibrary(
        previous: [String: RecentMeetingIndexEntry]
    ) -> LibraryTotalsScan? {
        guard let index = RecentMeetingsScanner.loadTodayIndex(previous: previous) else { return nil }
        let calendar = Calendar.current
        let meetings = index.map { entry -> (id: String, fact: TodayMeetingFact) in
            let item = entry.item
            var seconds: Int?
            if let start = item.startDate, let end = item.endDate, end > start {
                seconds = Int(end.timeIntervalSince(start).rounded())
            }
            return (item.id, TodayMeetingFact(date: item.date, durationSeconds: seconds, recordedAt: item.recordedAt))
        }
        let dictationDays = DictationTranscriptStore
            .savedDictationDayCounts(since: nil, calendar: calendar)
            .map { TodayDictationDayFact(day: $0.day, entries: $0.entries, words: $0.words) }
        let tally = LibraryTotalsTally.make(
            meetings: meetings,
            dictationDays: dictationDays,
            now: Date(),
            calendar: calendar
        )
        return LibraryTotalsScan(
            tally: tally,
            meetingIndex: Dictionary(index.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        )
    }
}
