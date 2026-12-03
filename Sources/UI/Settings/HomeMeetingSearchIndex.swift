import Foundation

// MARK: - Meetings search paging

/// Paging and debounce for the Home meetings search.
enum HomeMeetingSearchPaging {
    /// Matches shown per page; "Load more" adds another page.
    static let pageSize = 50
    /// Pause after the last keystroke before searching.
    static let debounceNanoseconds: UInt64 = 150_000_000

    /// Whether the search box holds a real query (not just spaces).
    static func isActive(query: String) -> Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The Starred filter searches the full library too, so old starred
    /// meetings show even when they're outside the recent slice.
    static func isActive(query: String, starredOnly: Bool) -> Bool {
        starredOnly || isActive(query: query)
    }
}

// MARK: - Meetings search index

/// In-memory index behind the Home meetings search, covering every saved
/// meeting rather than only the recent slice Home loads on screen.
///
/// Each entry keeps the Home row (without its audio attachment) and the
/// prepared haystack `HomeMeetingListFilter` searches: title, date words, and
/// named speakers. Building the index is the only disk work
/// (`RecentMeetingsScanner.loadSearchIndex`); each keystroke after that is an
/// in-memory scan. Rebuilds reuse entries whose file stamp is unchanged, so
/// refreshing after a save costs a directory listing, not a re-read of every
/// transcript.
struct HomeMeetingSearchIndex: Sendable {
    struct Entry: Sendable {
        let scanned: RecentMeetingIndexEntry
        let haystack: String
        /// Lowercased ASCII fast-path haystack, or `nil` when non-ASCII
        /// characters require Foundation's canonical Unicode matching.
        let foldedASCIIHaystack: String?

        init(scanned: RecentMeetingIndexEntry, haystack: String) {
            self.scanned = scanned
            self.haystack = haystack
            self.foldedASCIIHaystack = HomeMeetingListFilter.foldASCII(haystack)
        }

        var item: RecentMeetingItem { scanned.item }
    }

    struct SearchResult: Sendable {
        /// Newest first, at most the requested limit.
        let items: [RecentMeetingItem]
        /// True when more meetings match than `items` holds.
        let hasMore: Bool
    }

    /// Newest first.
    private(set) var entries: [Entry]
    /// Start of the day the haystacks were built. Their date words include
    /// "Today"/"Yesterday", so they go stale when the day rolls over.
    let day: Date
    private var entriesByPath: [String: Entry]
    /// Scanned rows keyed by path, for `RecentMeetingsScanner.loadSearchIndex`
    /// to reuse on the next rebuild. Cached once per index so warm rebuilds
    /// don't allocate a fresh dictionary copy every time.
    let scannedEntriesByPath: [String: RecentMeetingIndexEntry]

    init(entries: [Entry], day: Date) {
        self.entries = entries
        self.day = day
        let byPath = Self.index(entries)
        self.entriesByPath = byPath
        self.scannedEntriesByPath = Self.indexScanned(entries)
    }

    private init(
        entries: [Entry],
        day: Date,
        entriesByPath: [String: Entry],
        scannedEntriesByPath: [String: RecentMeetingIndexEntry]
    ) {
        self.entries = entries
        self.day = day
        self.entriesByPath = entriesByPath
        self.scannedEntriesByPath = scannedEntriesByPath
    }

    /// Builds the index from a scan, reusing `previous` entries (and their
    /// prepared haystacks) when a file's stamp hasn't changed and the
    /// previous index was built the same day.
    init(
        scanned: [RecentMeetingIndexEntry],
        previous: HomeMeetingSearchIndex? = nil,
        now: Date = Date(),
        calendar: Calendar = .current
    ) {
        let day = calendar.startOfDay(for: now)
        if let previous, previous.day == day {
            let reusable = previous.entriesByPath
            var entries: [Entry] = []
            entries.reserveCapacity(scanned.count)
            var reusedCount = 0
            for scannedEntry in scanned {
                if let existing = reusable[scannedEntry.path], existing.scanned.stamp == scannedEntry.stamp {
                    entries.append(existing)
                    reusedCount += 1
                } else {
                    let haystack = HomeMeetingListFilter.haystack(
                        for: HomeMeetingListFilter.searchFields(for: scannedEntry.item)
                    )
                    entries.append(Entry(scanned: scannedEntry, haystack: haystack))
                }
            }
            // When every scanned entry matched the previous index with no
            // additions or removals, reuse the existing path dictionaries.
            if reusedCount == scanned.count, scanned.count == previous.entries.count {
                self.init(
                    entries: entries,
                    day: day,
                    entriesByPath: previous.entriesByPath,
                    scannedEntriesByPath: previous.scannedEntriesByPath
                )
                return
            }
            self.init(entries: entries, day: day)
            return
        }
        let entries = scanned.map { scannedEntry in
            Entry(
                scanned: scannedEntry,
                haystack: HomeMeetingListFilter.haystack(
                    for: HomeMeetingListFilter.searchFields(for: scannedEntry.item)
                )
            )
        }
        self.init(entries: entries, day: day)
    }

    /// False once the day has rolled over since the build, so relative date
    /// words ("Today", "Yesterday") in the haystacks are wrong.
    func isCurrent(now: Date = Date(), calendar: Calendar = .current) -> Bool {
        calendar.startOfDay(for: now) == day
    }

    private static func index(_ entries: [Entry]) -> [String: Entry] {
        var dict: [String: Entry] = [:]
        dict.reserveCapacity(entries.count)
        for entry in entries where dict[entry.scanned.path] == nil {
            dict[entry.scanned.path] = entry
        }
        return dict
    }

    private static func indexScanned(_ entries: [Entry]) -> [String: RecentMeetingIndexEntry] {
        var dict: [String: RecentMeetingIndexEntry] = [:]
        dict.reserveCapacity(entries.count)
        for entry in entries where dict[entry.scanned.path] == nil {
            dict[entry.scanned.path] = entry.scanned
        }
        return dict
    }

    /// Meetings matching `query`, newest first, capped at `limit`. With
    /// `starredOnly`, only starred meetings match, and an empty query lists
    /// every starred one. Otherwise an empty query matches nothing: the
    /// caller shows the normal list instead.
    func search(query: String, limit: Int, starredOnly: Bool = false) -> SearchResult {
        let rawTokens = HomeMeetingListFilter.tokens(in: query)
        guard !rawTokens.isEmpty || starredOnly, limit > 0 else {
            return SearchResult(items: [], hasMore: false)
        }
        let foldedASCIITokens: [String]?
        if rawTokens.isEmpty {
            foldedASCIITokens = []
        } else {
            var folded: [String] = []
            folded.reserveCapacity(rawTokens.count)
            var allASCII = true
            for token in rawTokens {
                guard let ascii = HomeMeetingListFilter.foldASCII(token) else {
                    allASCII = false
                    break
                }
                folded.append(ascii)
            }
            foldedASCIITokens = allASCII ? folded : nil
        }

        var items: [RecentMeetingItem] = []
        items.reserveCapacity(min(limit, 64))
        for entry in entries {
            if starredOnly && !entry.item.isStarred { continue }
            if !rawTokens.isEmpty {
                let matched: Bool
                if let asciiTokens = foldedASCIITokens, let asciiHaystack = entry.foldedASCIIHaystack {
                    matched = HomeMeetingListFilter.matchesFoldedASCII(tokens: asciiTokens, foldedHaystack: asciiHaystack)
                } else {
                    matched = HomeMeetingListFilter.matches(tokens: rawTokens, haystack: entry.haystack)
                }
                if !matched { continue }
            }
            if items.count == limit {
                return SearchResult(items: items, hasMore: true)
            }
            items.append(entry.item)
        }
        return SearchResult(items: items, hasMore: false)
    }
}
