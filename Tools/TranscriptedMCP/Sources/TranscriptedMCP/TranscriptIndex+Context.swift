import Foundation
import SQLite3
import TranscriptedCaptureKit

// Cross-kind context (search and recent feed across meetings, dictations,
// and writing) plus the row counts behind the status tool. Split out of
// TranscriptIndex.swift; every query keeps its own queue.sync.

extension TranscriptIndex {
    // MARK: - Index counts (status tool + self-describing empty results)

    /// Row counts across the derived tables so agents can tell an unindexed
    /// library apart from a query that matched nothing.
    struct IndexCounts {
        let meetings: Int
        let dictationDays: Int
        let dictationEntries: Int
        let writingDays: Int
        let writingEntries: Int
    }

    func counts() throws -> IndexCounts {
        try queue.sync {
            IndexCounts(
                meetings: try scalarCount("SELECT COUNT(*) FROM meetings"),
                dictationDays: try scalarCount("SELECT COUNT(*) FROM dictation_days"),
                dictationEntries: try scalarCount("SELECT COUNT(*) FROM dictation_entries"),
                writingDays: try scalarCount("SELECT COUNT(*) FROM writing_days"),
                writingEntries: try scalarCount("SELECT COUNT(*) FROM writing_entries")
            )
        }
    }

    /// Single-value COUNT query. Must run inside `queue.sync`.
    private func scalarCount(_ sql: String) throws -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MCPIndexError.queryFailed(dbError())
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw MCPIndexError.queryFailed(dbError())
        }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// Size of the meaning-match pool read per kind. Large enough that the
    /// pool is every match above the store's similarity floor on a personal
    /// library, so counts are real and the requested count never reorders it.
    static let meaningPoolSize = 10_000

    /// Whether meaning search can run right now.
    var semanticSearchState: SemanticSearchState {
        guard let store = embeddingStore else { return .unavailable }
        return store.isSemanticSearchReady ? .ready : .loading
    }

    /// One `search`: word matches across the requested kinds in one ranked
    /// list, plus meaning matches when the mode asks for them (see
    /// SemanticSearchFusion for how the two combine). `hybrid` asks for them
    /// only while loose matches can clear `looseMatchFloor`; otherwise it
    /// never calls the embedder.
    func searchContext(
        query: String,
        speaker: String?,
        kind: ContextKind,
        dateFrom: String?,
        dateTo: String?,
        maxItems: Int = 10,
        mode: SearchMode = .lexical,
        snippetsPerItem: Int = 3,
        timeZone: TimeZone = .current,
        looseMatchFloor: Double = SemanticSearchFusion.looseMatchFloor
    ) throws -> ContextSearchResult {
        let parsed = SearchQuery(query)
        let words = try wordSearch(
            query: parsed, speaker: speaker, kind: kind, dateFrom: dateFrom, dateTo: dateTo,
            snippetsPerItem: snippetsPerItem, snippetItems: maxItems, timeZone: timeZone
        )
        let wantsMeaning = SemanticSearchFusion.wantsMeaning(mode, looseMatchFloor: looseMatchFloor)
        let meaning = wantsMeaning ? meaningSearch(
            query: String(query.prefix(SearchQuery.maxQueryCharacters)), speaker: speaker, kind: kind,
            dateFrom: dateFrom, dateTo: dateTo, snippetsPerItem: snippetsPerItem, timeZone: timeZone
        ) : nil
        // Read the state from what happened, not before it: the index can
        // finish loading between a snapshot and the query.
        let embeddedKindsInScope = kind.includes(.meeting) || (kind.includes(.dictation) && speaker == nil)
        let state: SemanticSearchState
        if meaning != nil {
            state = .ready
        } else if wantsMeaning, embeddedKindsInScope, embeddingStore != nil {
            state = .loading
        } else {
            state = semanticSearchState
        }
        var reply = SemanticSearchFusion.reply(
            SemanticSearchFusion.Request(
                query: parsed, requestedMode: mode, semanticState: state, kind: kind, speaker: speaker, maxItems: maxItems,
                looseMatchFloor: looseMatchFloor
            ),
            words: words,
            meaning: meaning
        )
        SearchSnippetWindow.apply(to: &reply, words: parsed.terms.map(\.word))
        return reply
    }

    /// Meaning matches for every embedded kind in scope, ordered by cosine
    /// similarity across kinds. Nil when the store is missing or not admitting
    /// queries, or when nothing in scope has vectors (writing never does).
    private func meaningSearch(
        query: String,
        speaker: String?,
        kind: ContextKind,
        dateFrom: String?,
        dateTo: String?,
        snippetsPerItem: Int,
        timeZone: TimeZone
    ) -> [RankedSearchItem]? {
        guard let store = embeddingStore else { return nil }
        func ranked(_ group: ContextSearchGroup) -> RankedSearchItem {
            var group = group
            let score = group.score ?? 0
            group.score = SearchScoring.displayed(score)
            group.match = .meaning
            return RankedSearchItem(group: group, score: score, strength: 0)
        }

        var items: [RankedSearchItem] = []
        var searched = false
        if kind.includes(.meeting) {
            guard let meetings = store.semanticSearchUtterancesIfAvailable(
                query: query, speaker: speaker, dateFrom: dateFrom, dateTo: dateTo,
                maxMeetings: Self.meaningPoolSize, snippetsPerMeeting: snippetsPerItem
            ) else { return nil }
            searched = true
            items += meetings.results.map { meeting in
                ranked(ContextSearchGroup(
                    kind: .meeting,
                    title: meeting.meetingTitle,
                    filename: meeting.filename,
                    entryId: nil,
                    date: meeting.meetingDate,
                    datetime: meeting.meetingDateTime,
                    snippets: meeting.snippets.map {
                        ContextSearchSnippet(text: $0.text, speaker: $0.speaker, speakerId: $0.speakerId, timestamp: $0.timestamp, sourceAppName: nil, delivery: nil)
                    },
                    score: meeting.score
                ))
            }
        }
        if kind.includes(.dictation), speaker == nil {
            guard let entries = store.semanticSearchDictationEntriesIfAvailable(
                query: query, dateFrom: dateFrom, dateTo: dateTo, maxItems: Self.meaningPoolSize
            ) else { return nil }
            searched = true
            items += entries.map(ranked)
        }
        return searched ? SearchOrdering.sorted(items, timeZone: timeZone) : nil
    }

    func listRecentContext(kind: ContextKind, count: Int, dateFrom: String? = nil, dateTo: String? = nil, timeZone: TimeZone = .current) throws -> RecentContextResult {
        var items: [RecentContextItem] = []

        if kind.includes(.meeting) {
            let meetings = try queryMeetings(
                count: count,
                dateFrom: dateFrom,
                dateTo: dateTo,
                includeFirstUtterance: true
            )
            items.append(contentsOf: meetings.map {
                let meeting = $0.summary
                let firstUtterance = $0.firstUtterance
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return RecentContextItem(
                    kind: .meeting,
                    title: meeting.title ?? meeting.filename,
                    filename: meeting.filename,
                    entryId: nil,
                    date: meeting.date,
                    datetime: meeting.datetime,
                    preview: firstUtterance.isEmpty ? "No transcript captured." : String(firstUtterance.prefix(220)),
                    wordCount: meeting.wordCount,
                    speakers: uniqueSpeakerNames(from: meeting.speakers.map(\.name)),
                    sourceAppName: nil,
                    delivery: nil
                )
            })
        }

        if kind.includes(.dictation) {
            items.append(contentsOf: try listRecentDictationEntries(count: count, dateFrom: dateFrom, dateTo: dateTo))
        }

        if kind.includes(.writing) {
            items.append(contentsOf: try listRecentWritingEntries(count: count, dateFrom: dateFrom, dateTo: dateTo))
        }

        // Meetings store local wall clock ("2026-10-06T21:00:00"); dictation
        // and writing store UTC ("2026-10-07T01:00:00.000Z"). Compare real
        // instants, not strings, or the feed is off by the UTC offset.
        let instant = RecentContextInstantParser(timeZone: timeZone)
        let sorted = items
            .map { (item: $0, date: instant.date(from: $0.datetime) ?? .distantPast) }
            .sorted { $0.date != $1.date ? $0.date > $1.date : $0.item.datetime > $1.item.datetime }
            .map(\.item)
        return RecentContextResult(items: Array(sorted.prefix(max(1, min(count, 50)))))
    }

    private func uniqueSpeakerNames(from names: [String]) -> [String] {
        var seen: Set<String> = []
        var ordered: [String] = []

        for name in names {
            let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !normalized.isEmpty, seen.insert(normalized).inserted else { continue }
            ordered.append(name)
        }

        return ordered
    }
}

/// Parses the recent feed's mixed datetime strings into instants: ISO 8601
/// with a zone (dictation, writing), or a zoneless local wall-clock time
/// (meetings), read in `timeZone`.
struct RecentContextInstantParser {
    private let zoned: [ISO8601DateFormatter]
    private let local: [DateFormatter]

    init(timeZone: TimeZone) {
        let options: [ISO8601DateFormatter.Options] = [[.withInternetDateTime, .withFractionalSeconds], [.withInternetDateTime]]
        zoned = options.map {
            let f = ISO8601DateFormatter()
            f.formatOptions = $0
            return f
        }
        local = ["yyyy-MM-dd'T'HH:mm:ssZ", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm"].map {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.calendar = Calendar(identifier: .gregorian)
            f.timeZone = timeZone
            f.dateFormat = $0
            return f
        }
    }

    func date(from value: String) -> Date? {
        for f in zoned { if let d = f.date(from: value) { return d } }
        for f in local { if let d = f.date(from: value) { return d } }
        return nil
    }
}
