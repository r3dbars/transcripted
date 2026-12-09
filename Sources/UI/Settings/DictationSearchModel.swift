import Foundation
import SwiftUI

/// Runs Find on the Dictations page over every saved dictation, not just the
/// loaded page of ten. Typing is debounced; the library is read once off the
/// main thread and reused until the page says it changed (a save, a delete,
/// an undo, a refresh). Matching is `DictationSearch`.
///
/// The cached library is every saved dictation's text, so it isn't kept
/// longer than Find needs it: it goes when the window closes and a while after
/// the search box is cleared. The results on screen stay either way, so
/// reopening shows the same page; only the next query reads the library again.
@MainActor
final class DictationSearchModel: ObservableObject {
    @Published private(set) var sections: [HomeDaySection<SavedDictationEntry>] = []
    @Published private(set) var isSearching = false
    @Published private(set) var canLoadMore = false

    /// Far above any real library; `recentSavedDictations` stops early when
    /// the files run out.
    private static let libraryReadLimit = 1_000_000

    private var query = ""
    private var limit = DictationSearch.pageSize
    private var matches: [SavedDictationEntry] = []
    private var library: [SavedDictationEntry]?
    private var libraryRead: Task<[SavedDictationEntry], Never>?
    private var task: Task<Void, Never>?
    /// Set when the library changed while the window was closed; the next
    /// `resumeIfStale()` runs the search the change would have run.
    private var needsRerun = false
    /// False after the window closes, until the page shows again: a read
    /// that finishes in between is used once and not kept.
    private var keepsLibrary = true
    private var idleRelease: Task<Void, Never>?
    private let idleLibraryRelease: Duration
    private let typingDebounce: Duration
    private let readLibrary: @Sendable (Int) async -> [SavedDictationEntry]

    /// `idleLibraryRelease` is how long a cleared search box keeps the
    /// library read, so quick query edits don't read it again.
    /// `typingDebounce` is the pause after a keystroke before a search runs.
    init(
        idleLibraryRelease: Duration = .seconds(30),
        typingDebounce: Duration = .milliseconds(180),
        readLibrary: @escaping @Sendable (Int) async -> [SavedDictationEntry] = readSavedDictationLibrary
    ) {
        self.idleLibraryRelease = idleLibraryRelease
        self.typingDebounce = typingDebounce
        self.readLibrary = readLibrary
    }

    /// True while a library read is cached or still tracked (for tests).
    var holdsLibrary: Bool { library != nil || libraryRead != nil }

    var isActive: Bool { DictationSearch.isActive(query: query) }

    func update(query newQuery: String) {
        let trimmed = newQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != query else { return }
        query = trimmed
        limit = DictationSearch.pageSize
        // The old results stay up until this pass lands, but their Load more
        // belonged to the old query.
        canLoadMore = false
        run(debounce: true)
    }

    func loadMore() {
        guard isActive, !isSearching, canLoadMore else { return }
        limit += DictationSearch.pageSize
        publish()
    }

    /// Something on disk changed; read the library again on the next pass.
    func libraryChanged() {
        invalidateLibrary()
        needsRerun = false
        if isActive {
            run(debounce: false)
        }
    }

    /// The library changed while the window is closed: forget the cached
    /// read but don't read anything now. A closed window does no I/O.
    func libraryChangedWhileClosed() {
        task?.cancel()
        task = nil
        invalidateLibrary()
        isSearching = false
        canLoadMore = false
        needsRerun = isActive
    }

    /// The window closed: let go of the cached library read. The results on
    /// screen, their matches and Load more stay, so reopening is unchanged. A
    /// search still waiting out the typing pause or running stops here and
    /// runs again when the page shows, so a closed window starts no read.
    func releaseLibraryForClosedWindow() {
        keepsLibrary = false
        idleRelease?.cancel()
        idleRelease = nil
        library = nil
        cancelLibraryRead()
        if isSearching {
            task?.cancel()
            task = nil
            isSearching = false
            needsRerun = isActive
        }
    }

    /// The page is showing again: run the search a closed-window change put off.
    func resumeIfStale() {
        keepsLibrary = true
        guard needsRerun else { return }
        needsRerun = false
        if isActive {
            run(debounce: false)
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        idleRelease?.cancel()
        idleRelease = nil
        query = ""
        invalidateLibrary()
        needsRerun = false
        matches = []
        sections = []
        isSearching = false
        canLoadMore = false
    }

    private func run(debounce: Bool) {
        task?.cancel()
        guard isActive else {
            cancelLibraryRead()
            task = nil
            matches = []
            sections = []
            isSearching = false
            canLoadMore = false
            scheduleIdleLibraryRelease()
            return
        }
        idleRelease?.cancel()
        idleRelease = nil
        isSearching = true
        let passQuery = query
        let pause = typingDebounce
        task = Task { [weak self] in
            if debounce {
                try? await Task.sleep(for: pause)
            }
            guard !Task.isCancelled, let entries = await self?.entriesForSearch(),
                  !Task.isCancelled else { return }
            let matching = Task.detached(priority: .userInitiated) {
                DictationSearch.matches(entries, query: passQuery)
            }
            let found = await withTaskCancellationHandler {
                await matching.value
            } onCancel: {
                matching.cancel()
            }
            guard let self, !Task.isCancelled, passQuery == self.query else { return }
            self.matches = found
            self.isSearching = false
            self.publish()
        }
    }

    /// Drops the cached read once the search box has stayed empty a while.
    private func scheduleIdleLibraryRelease() {
        idleRelease?.cancel()
        guard library != nil else {
            idleRelease = nil
            return
        }
        let delay = idleLibraryRelease
        idleRelease = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, !self.isActive else { return }
            self.library = nil
            self.idleRelease = nil
        }
    }

    private func invalidateLibrary() {
        library = nil
        cancelLibraryRead()
    }

    /// Stops a library read still under way. It stays tracked so the next
    /// search waits for it instead of overlapping a second read, and is let
    /// go once it ends so its result isn't held.
    private func cancelLibraryRead() {
        // A read already cancelled here already has its cleanup waiting.
        guard let read = libraryRead, !read.isCancelled else { return }
        read.cancel()
        Task { [weak self] in
            _ = await read.value
            guard let self, self.libraryRead == read else { return }
            self.libraryRead = nil
        }
    }

    private func entriesForSearch() async -> [SavedDictationEntry]? {
        guard !Task.isCancelled else { return nil }
        if let library { return library }

        // A query can reuse a read of the same library. When the library
        // changes, drain the cancelled read before starting its replacement.
        if let libraryRead, libraryRead.isCancelled {
            _ = await libraryRead.value
            guard !Task.isCancelled else { return nil }
            self.libraryRead = nil
        }

        let read: Task<[SavedDictationEntry], Never>
        if let libraryRead {
            read = libraryRead
        } else {
            let readLimit = Self.libraryReadLimit
            let readLibrary = self.readLibrary
            read = Task.detached(priority: .userInitiated) {
                guard !Task.isCancelled else { return [] }
                return await readLibrary(readLimit)
            }
            libraryRead = read
        }

        let entries = await read.value
        guard !Task.isCancelled, !read.isCancelled else { return nil }
        libraryRead = nil
        if keepsLibrary {
            library = entries
        }
        return entries
    }

    private func publish() {
        let visible = Array(matches.prefix(limit))
        sections = HomeViewModel.groupByDay(visible, dateForItem: \.createdAt)
        canLoadMore = matches.count > limit
    }
}

/// The real library read. Runs inside the search's detached task, never on
/// the main actor; tests pass their own reader.
private let readSavedDictationLibrary: @Sendable (Int) async -> [SavedDictationEntry] = { limit in
    DictationTranscriptStore.recentSavedDictations(limit: limit)
}
