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

    /// Where meaning search stands (`status`, and the search reply's
    /// progress). A helper without an embedder says so.
    var meaningState: MeaningState {
        meaning?.state() ?? .unavailable(reason: "this helper has no embedding backend")
    }

    /// One `search`. In `hybrid` and `semantic`, when the meaning index has
    /// vectors in scope and the query embeds, items are ranked by meaning
    /// (see MeaningRanking); otherwise, and always in `lexical`, by word
    /// matching alone. SemanticSearchFusion builds the reply either way.
    func searchContext(
        query: String,
        speaker: String?,
        kind: ContextKind,
        dateFrom: String?,
        dateTo: String?,
        maxItems: Int = 10,
        mode: SearchMode = .lexical,
        snippetsPerItem: Int = 3,
        timeZone: TimeZone = .current
    ) throws -> ContextSearchResult {
        let parsed = SearchQuery(query)
        meaning?.noteActivity()

        var state: MeaningState?
        var vectorRun: (snapshot: MeaningSnapshot, vector: [Float], coverage: [Int64: Set<Int>])?
        var embeddingFailed = false
        if mode != .lexical {
            state = meaningState
            if let meaning {
                if state == .modelMissing { meaning.embedder.noteModelWanted() }
                if !parsed.isEmpty, let snapshot = meaning.snapshot() {
                    if let vector = meaning.queryVector(query) {
                        vectorRun = (snapshot, vector, meaning.coverage(for: parsed))
                    } else {
                        embeddingFailed = true
                    }
                }
            }
        }

        // With a meaning run every word match may be shown, so each gets its
        // snippets; word search alone only builds them for the top items.
        let words = try wordSearch(
            query: parsed, speaker: speaker, kind: kind, dateFrom: dateFrom, dateTo: dateTo,
            snippetsPerItem: snippetsPerItem, snippetItems: vectorRun == nil ? maxItems : Int.max, timeZone: timeZone
        )
        var ranked: MeaningRanking.Outcome?
        if let vectorRun {
            let scope = MeaningRanking.Scope(kind: kind, speaker: speaker, dateFrom: dateFrom, dateTo: dateTo)
            let outcome = MeaningRanking.rank(
                snapshot: vectorRun.snapshot, query: vectorRun.vector, coverage: vectorRun.coverage,
                termCount: parsed.terms.count, scope: scope, words: words,
                mode: mode == .semantic ? .semantic : .hybrid, maxItems: maxItems, snippetsPerItem: snippetsPerItem,
                queryWords: parsed.terms.map(\.word), timeZone: timeZone
            )
            // Nothing in scope has a vector yet (for example only writing
            // asked for while meetings are indexed): a word search.
            ranked = outcome.vectorsInScope > 0 ? outcome : nil
        }
        var reply = SemanticSearchFusion.reply(
            SemanticSearchFusion.Request(
                query: parsed, requestedMode: mode, meaningState: state, kind: kind, speaker: speaker,
                maxItems: maxItems, queryEmbeddingFailed: embeddingFailed
            ),
            words: words,
            meaning: ranked
        )
        SearchSnippetWindow.apply(to: &reply, words: parsed.terms.map(\.word))
        return reply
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
