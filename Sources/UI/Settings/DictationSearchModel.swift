import Foundation
import SwiftUI

/// Runs Find on the Dictations page over every saved dictation, not just the
/// loaded page of ten. Typing is debounced; the library is read once off the
/// main thread and reused until the page says it changed (a save, a delete,
/// an undo, a refresh). Matching is `DictationSearch`.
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
    private let readLibrary: @Sendable (Int) async -> [SavedDictationEntry]

    init(readLibrary: @escaping @Sendable (Int) async -> [SavedDictationEntry] = readSavedDictationLibrary) {
        self.readLibrary = readLibrary
    }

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

    /// The page is showing again: run the search a closed-window change put off.
    func resumeIfStale() {
        guard needsRerun else { return }
        needsRerun = false
        if isActive {
            run(debounce: false)
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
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
            libraryRead?.cancel()
            task = nil
            matches = []
            sections = []
            isSearching = false
            canLoadMore = false
            return
        }
        isSearching = true
        let passQuery = query
        task = Task { [weak self] in
            if debounce {
                try? await Task.sleep(nanoseconds: 180_000_000)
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

    private func invalidateLibrary() {
        library = nil
        libraryRead?.cancel()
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
        library = entries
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
