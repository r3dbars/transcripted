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

    /// Every capture file in the word index with its stamp, so meaning
    /// passages cut from a deleted or older version of a file are not used.
    func fileStamps() throws -> [String: Double] {
        try queue.sync {
            var stamps: [String: Double] = [:]
            let sql = """
                SELECT filename, json_modified_at FROM meetings
                UNION ALL SELECT filename, json_modified_at FROM dictation_days
                UNION ALL SELECT filename, json_modified_at FROM writing_days
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                sqlite3_finalize(stmt)
                throw MCPIndexError.queryFailed(dbError())
            }
            defer { sqlite3_finalize(stmt) }
            while true {
                let status = sqlite3_step(stmt)
                if status == SQLITE_DONE { break }
                guard status == SQLITE_ROW else { throw MCPIndexError.queryFailed(dbError()) }
                stamps[colText(stmt, 0)] = sqlite3_column_double(stmt, 1)
            }
            return stamps
        }
    }

    /// One `search`. In `hybrid` and `semantic`, when meaning search is ready
    /// or indexing, the meaning index has usable vectors in scope, and the
    /// query embeds, items are ranked by meaning (see MeaningRanking);
    /// otherwise, and always in `lexical`, by word matching alone, and the
    /// meaning tables are not read at all. SemanticSearchFusion builds the
    /// reply either way.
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
        enabledKinds: Set<ContextKind> = [.meeting, .dictation, .writing],
        noteBackgroundActivity: Bool = true
    ) throws -> ContextSearchResult {
        let parsed = SearchQuery(query)

        var state: MeaningState?
        var paused = false
        var vectorRun: (snapshot: MeaningSnapshot, vector: [Float], coverage: [UInt16])?
        var embeddingFailed = false
        var meaningBusy = false
        if mode != .lexical {
            if noteBackgroundActivity {
                meaning?.noteActivity()
            }
            if let meaning {
                let plan = meaning.plan()
                state = plan.state
                paused = plan.paused
                // A search wanted meaning and this Mac is not set up for it:
                // leave the marker the app reads to finish the setup.
                if noteBackgroundActivity, plan.state == .modelMissing || plan.state == .unavailable(reason: MeaningSearch.notSetUpReason) {
                    meaning.embedder.noteModelWanted()
                }
                if !parsed.isEmpty, plan.state.allowsMeaning, let snapshot = plan.snapshot {
                    switch meaning.query(query) {
                    case .vector(let vector):
                        vectorRun = (snapshot, vector, meaning.coverage(for: parsed, snapshot: snapshot))
                    case .failed:
                        embeddingFailed = true
                    case .busy:
                        meaningBusy = true
                    }
                }
            } else {
                state = meaningState
            }
        }

        // Meaning ranking can promote any word match into the final prefix.
        let words = try wordSearch(
            query: parsed, speaker: speaker, kind: kind, dateFrom: dateFrom, dateTo: dateTo,
            snippetsPerItem: snippetsPerItem, snippetItems: vectorRun == nil ? maxItems : nil,
            timeZone: timeZone, enabledKinds: enabledKinds
        )
        var run: SemanticSearchFusion.MeaningRun?
        if let vectorRun, let meaning {
            let scope = MeaningRanking.Scope(
                kind: kind, speaker: speaker, dateFrom: dateFrom, dateTo: dateTo,
                enabledKinds: enabledKinds
            )
            let outcome = MeaningRanking.rank(
                snapshot: vectorRun.snapshot, query: vectorRun.vector, coverage: vectorRun.coverage,
                termCount: parsed.terms.count, scope: scope, words: words,
                mode: mode == .semantic ? .semantic : .hybrid, liveStamps: try fileStamps(), timeZone: timeZone
            )
            // Nothing usable in scope has a vector (for example only writing
            // asked for while meetings are indexed): a word search.
            if outcome.vectorsInScope > 0 {
                let shown = outcome.ordered.prefix(max(1, maxItems))
                let details = meaning.store.passageDetails(ids: MeaningRanking.detailIDs(shown, snapshot: vectorRun.snapshot))
                let items = MeaningRanking.items(
                    shown, snapshot: vectorRun.snapshot, details: details, speaker: speaker,
                    queryWords: parsed.terms.map(\.word), snippetsPerItem: snippetsPerItem
                )
                run = SemanticSearchFusion.MeaningRun(outcome: outcome, items: items)
            }
        }
        var reply = SemanticSearchFusion.reply(
            SemanticSearchFusion.Request(
                query: parsed, requestedMode: mode, meaningState: state, kind: kind, speaker: speaker,
                maxItems: maxItems, queryEmbeddingFailed: embeddingFailed, meaningPaused: paused, meaningBusy: meaningBusy,
                meetingsEnabled: enabledKinds.contains(.meeting)
            ),
            words: words,
            meaning: run
        )
        SearchSnippetWindow.apply(to: &reply, words: parsed.terms.map(\.word))
        return reply
    }

    /// Runs a single FTS5 word search and optionally fuses meaning vectors to
    /// produce both lexical-only and hybrid replies in one pass (avoiding
    /// duplicate FTS5 scans).
    func compareSearchContext(
        query: String,
        maxItems: Int = 5,
        snippetsPerItem: Int = 2,
        timeZone: TimeZone = .current,
        enabledKinds: Set<ContextKind> = [.meeting, .dictation, .writing]
    ) throws -> (lexical: ContextSearchResult, hybrid: ContextSearchResult?, meaningState: MeaningState?, semanticReady: Bool) {
        let parsed = SearchQuery(query)

        var state: MeaningState?
        var paused = false
        var vectorRun: (snapshot: MeaningSnapshot, vector: [Float], coverage: [UInt16])?
        var embeddingFailed = false
        if let meaning {
            let plan = meaning.plan()
            state = plan.state
            paused = plan.paused
            if !parsed.isEmpty, plan.state.allowsMeaning, let snapshot = plan.snapshot {
                switch meaning.query(query) {
                case .vector(let vector):
                    vectorRun = (snapshot, vector, meaning.coverage(for: parsed, snapshot: snapshot))
                case .failed:
                    embeddingFailed = true
                case .busy:
                    break  // other searches filled the queue: words only, nothing failed
                }
            }
        } else {
            state = meaningState
        }

        let words = try wordSearch(
            query: parsed,
            speaker: nil,
            kind: .all,
            dateFrom: nil,
            dateTo: nil,
            snippetsPerItem: snippetsPerItem,
            // Meaning ranking can promote any word match into the final
            // prefix, so every match keeps its text, as in searchContext.
            snippetItems: vectorRun == nil ? maxItems : nil,
            timeZone: timeZone,
            enabledKinds: enabledKinds
        )

        var lexicalReply = SemanticSearchFusion.reply(
            SemanticSearchFusion.Request(
                query: parsed,
                requestedMode: .lexical,
                meaningState: nil,
                kind: .all,
                speaker: nil,
                maxItems: maxItems,
                queryEmbeddingFailed: false,
                meaningPaused: false
            ),
            words: words,
            meaning: nil
        )
        SearchSnippetWindow.apply(to: &lexicalReply, words: parsed.terms.map(\.word))

        var run: SemanticSearchFusion.MeaningRun?
        if let vectorRun, let meaning {
            let scope = MeaningRanking.Scope(
                kind: .all,
                speaker: nil,
                dateFrom: nil,
                dateTo: nil,
                enabledKinds: enabledKinds
            )
            let outcome = MeaningRanking.rank(
                snapshot: vectorRun.snapshot,
                query: vectorRun.vector,
                coverage: vectorRun.coverage,
                termCount: parsed.terms.count,
                scope: scope,
                words: words,
                mode: .hybrid,
                liveStamps: try fileStamps(),
                timeZone: timeZone
            )
            if outcome.vectorsInScope > 0 {
                let shown = outcome.ordered.prefix(max(1, maxItems))
                let details = meaning.store.passageDetails(ids: MeaningRanking.detailIDs(shown, snapshot: vectorRun.snapshot))
                let items = MeaningRanking.items(
                    shown,
                    snapshot: vectorRun.snapshot,
                    details: details,
                    speaker: nil,
                    queryWords: parsed.terms.map(\.word),
                    snippetsPerItem: snippetsPerItem
                )
                run = SemanticSearchFusion.MeaningRun(outcome: outcome, items: items)
            }
        }

        let semanticReady = run != nil && !embeddingFailed && !paused
        var hybridReply: ContextSearchResult?
        if semanticReady {
            var reply = SemanticSearchFusion.reply(
                SemanticSearchFusion.Request(
                    query: parsed,
                    requestedMode: .hybrid,
                    meaningState: state,
                    kind: .all,
                    speaker: nil,
                    maxItems: maxItems,
                    queryEmbeddingFailed: embeddingFailed,
                    meaningPaused: paused
                ),
                words: words,
                meaning: run
            )
            SearchSnippetWindow.apply(to: &reply, words: parsed.terms.map(\.word))
            hybridReply = reply
        }

        let finalState = embeddingFailed ? (meaning?.state() ?? state) : state
        return (lexicalReply, hybridReply, finalState, semanticReady)
    }

    func listRecentContext(
        kind: ContextKind,
        count: Int,
        dateFrom: String? = nil,
        dateTo: String? = nil,
        timeZone: TimeZone = .current,
        enabledKinds: Set<ContextKind> = [.meeting, .dictation, .writing]
    ) throws -> RecentContextResult {
        var items: [RecentContextItem] = []

        if kind.includes(.meeting), enabledKinds.contains(.meeting) {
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

        if kind.includes(.dictation), enabledKinds.contains(.dictation) {
            items.append(contentsOf: try listRecentDictationEntries(count: count, dateFrom: dateFrom, dateTo: dateTo))
        }

        if kind.includes(.writing), enabledKinds.contains(.writing) {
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
/// (meetings), read in `timeZone`. Lazily constructs formatters and routes
/// directly by string shape to avoid failing ICU parses on the common paths.
final class RecentContextInstantParser {
    private let timeZone: TimeZone
    private lazy var zonedFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private lazy var zonedWhole: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private lazy var localZoned: DateFormatter = makeLocalFormatter("yyyy-MM-dd'T'HH:mm:ssZ")
    private lazy var localSeconds: DateFormatter = makeLocalFormatter("yyyy-MM-dd'T'HH:mm:ss")
    private lazy var localMinutes: DateFormatter = makeLocalFormatter("yyyy-MM-dd'T'HH:mm")

    init(timeZone: TimeZone) {
        self.timeZone = timeZone
    }

    private func makeLocalFormatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = timeZone
        f.dateFormat = format
        return f
    }

    func date(from value: String) -> Date? {
        if let fast = parseFastISO(value) { return fast }
        // Fallback through full precedence order for non-standard shapes.
        if let d = zonedFractional.date(from: value) { return d }
        if let d = zonedWhole.date(from: value) { return d }
        if let d = localZoned.date(from: value) { return d }
        if let d = localSeconds.date(from: value) { return d }
        return localMinutes.date(from: value)
    }

    /// Zero-allocation ASCII parser for standard ISO-8601 timestamps
    /// (`YYYY-MM-DDTHH:MM`, `YYYY-MM-DDTHH:MM:SS`, optional `.fff`, optional `Z`
    /// or `±HH:MM` / `±HHMM`). Matches `CaptureTime.offsetForWallClock` on
    /// zoneless local times and falls back to `DateFormatter` for anything else.
    private func parseFastISO(_ value: String) -> Date? {
        let bytes = Array(value.utf8)
        let n = bytes.count
        guard n >= 16, bytes[4] == 0x2D, bytes[7] == 0x2D, bytes[10] == 0x54, bytes[13] == 0x3A else {
            return nil
        }
        @inline(__always) func d2(_ i: Int) -> Int? {
            let a = bytes[i], b = bytes[i + 1]
            guard a >= 0x30, a <= 0x39, b >= 0x30, b <= 0x39 else { return nil }
            return Int(a - 0x30) * 10 + Int(b - 0x30)
        }
        guard let yHi = d2(0), let yLo = d2(2),
              let month = d2(5), let day = d2(8),
              let hour = d2(11), let minute = d2(14) else { return nil }
        let year = yHi * 100 + yLo
        guard (1...12).contains(month), (1...31).contains(day),
              (0...23).contains(hour), (0...59).contains(minute) else { return nil }

        var idx = 16
        var second = 0
        var frac = 0.0
        if idx < n, bytes[idx] == 0x3A {
            guard idx + 2 < n, let s = d2(idx + 1), (0...59).contains(s) else { return nil }
            second = s
            idx += 3
            if idx < n, bytes[idx] == 0x2E { // '.'
                idx += 1
                var scale = 0.1
                var hasFracDigit = false
                while idx < n, bytes[idx] >= 0x30, bytes[idx] <= 0x39 {
                    frac += Double(bytes[idx] - 0x30) * scale
                    scale *= 0.1
                    hasFracDigit = true
                    idx += 1
                }
                guard hasFracDigit else { return nil }
            }
        }

        // Validate calendar day (reject Feb 30, etc.) via daysFromCivil round-trip.
        let days = Self.daysFromCivil(year: year, month: month, day: day)
        guard Self.isValidCivil(year: year, month: month, day: day) else { return nil }
        let wallUTCSeconds = Double(days * 86_400 + hour * 3_600 + minute * 60 + second) + frac

        if idx == n {
            let wallDate = Date(timeIntervalSince1970: wallUTCSeconds)
            let offset = CaptureTime.offsetForWallClock(wallDate, in: timeZone)
            return Date(timeIntervalSince1970: wallUTCSeconds - Double(offset))
        }
        let tzByte = bytes[idx]
        if tzByte == 0x5A || tzByte == 0x7A { // 'Z' / 'z'
            guard idx + 1 == n else { return nil }
            return Date(timeIntervalSince1970: wallUTCSeconds)
        }
        if tzByte == 0x2B || tzByte == 0x2D { // '+' / '-'
            let sign = tzByte == 0x2D ? -1 : 1
            idx += 1
            guard idx + 1 < n, let tzH = d2(idx), tzH <= 23 else { return nil }
            idx += 2
            var tzM = 0
            if idx < n {
                if bytes[idx] == 0x3A { idx += 1 }
                guard idx + 1 < n, let m = d2(idx), m <= 59 else { return nil }
                tzM = m
                idx += 2
            }
            guard idx == n else { return nil }
            let offset = sign * (tzH * 3_600 + tzM * 60)
            return Date(timeIntervalSince1970: wallUTCSeconds - Double(offset))
        }
        return nil
    }

    private static func isValidCivil(year: Int, month: Int, day: Int) -> Bool {
        let maxDay: Int
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: maxDay = 31
        case 4, 6, 9, 11: maxDay = 30
        case 2:
            let leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            maxDay = leap ? 29 : 28
        default: return false
        }
        return day >= 1 && day <= maxDay
    }

    /// Howard Hinnant's exact civil-date to Unix days since 1970-01-01.
    private static func daysFromCivil(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }
}
