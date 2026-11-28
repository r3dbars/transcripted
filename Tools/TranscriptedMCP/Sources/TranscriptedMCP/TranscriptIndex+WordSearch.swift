import Foundation
import SQLite3
import TranscriptedCaptureKit

/// Every word match for one query in one scope, already ordered. The pool is
/// every qualifying item, so the requested count only cuts it and never
/// changes the order at the top.
struct WordSearchOutcome {
    let items: [RankedSearchItem]
    /// Indexes of query terms found in at least one in-scope row.
    let presentTerms: Set<Int>
}

// Word search across meetings (transcript turns and summary documents),
// dictation and writing, scored on one scale (see SearchScoring). One FTS5
// lookup per term and table gives each term's rows and its library-wide
// document frequency; one filtered OR query per table gives the in-scope
// candidates with their relevance. Runs on `queue` like every other query.

extension TranscriptIndex {
    /// Cap on candidate rows read per table, strongest first. Personal-scale
    /// libraries stay far below it.
    static let maxWordCandidateRows = 50_000

    private struct WordTable {
        let fts: String
        let content: String
        /// FTS5 columns words are matched against; nil means every column.
        /// Speaker labels and app names are left out so "you" or an app name
        /// can't match whole tables.
        let columns: [String]?
    }

    private static let utteranceTable = WordTable(fts: "utterances_fts", content: "utterances", columns: ["text"])
    private static let summaryTable = WordTable(fts: "meeting_summary_documents_fts", content: "meeting_summary_documents", columns: nil)
    private static let dictationTable = WordTable(fts: "dictation_entries_fts", content: "dictation_entries", columns: ["text", "title"])
    private static let writingTable = WordTable(fts: "writing_entries_fts", content: "writing_entries", columns: ["text", "title"])

    func wordSearch(
        query: SearchQuery,
        speaker: String?,
        kind: ContextKind,
        dateFrom: String?,
        dateTo: String?,
        snippetsPerItem: Int = 3,
        snippetItems: Int = 50,
        timeZone: TimeZone = .current
    ) throws -> WordSearchOutcome {
        guard !query.isEmpty else { return WordSearchOutcome(items: [], presentTerms: []) }
        return try queue.sync {
            let scope: [(table: WordTable, inScope: Bool)] = [
                (Self.utteranceTable, kind.includes(.meeting)),
                (Self.summaryTable, kind.includes(.meeting) && speaker == nil),
                (Self.dictationTable, kind.includes(.dictation) && speaker == nil),
                (Self.writingTable, kind.includes(.writing) && speaker == nil),
            ]

            // Library-wide weights, whatever the filters, so scores mean the
            // same thing in every scope.
            var totalRows = 0
            var documentFrequency = [Int](repeating: 0, count: query.terms.count)
            var termRows: [String: [Set<Int64>]] = [:]
            for (table, inScope) in scope {
                totalRows += try wordSearchCount("SELECT COUNT(*) FROM \(table.content)", bindings: [])
                var sets: [Set<Int64>] = []
                for index in query.terms.indices {
                    let match = query.matchExpression(forTermAt: index, columns: table.columns)
                    if inScope {
                        let rows = try wordSearchRowIDs(table: table, match: match)
                        documentFrequency[index] += rows.count
                        sets.append(rows)
                    } else {
                        documentFrequency[index] += try wordSearchCount(
                            "SELECT COUNT(*) FROM \(table.fts) WHERE \(table.fts) MATCH ?", bindings: [.text(match)]
                        )
                    }
                }
                if inScope { termRows[table.fts] = sets }
            }
            let weights = documentFrequency.map { SearchScoring.weight(documentFrequency: $0, totalRows: totalRows) }
            let context = WordScoringContext(query: query, weights: weights, snippetsPerItem: snippetsPerItem)

            var present: Set<Int> = []
            func terms(for rowID: Int64, in table: WordTable) -> Set<Int> {
                guard let sets = termRows[table.fts] else { return [] }
                var found: Set<Int> = []
                for (index, rows) in sets.enumerated() where rows.contains(rowID) { found.insert(index) }
                present.formUnion(found)
                return found
            }

            var items: [RankedSearchItem] = []
            var plans: [String: MeetingSnippetPlan] = [:]
            if kind.includes(.meeting) {
                let turns = try meetingTurnCandidates(query: query, speaker: speaker, dateFrom: dateFrom, dateTo: dateTo) {
                    terms(for: $0, in: Self.utteranceTable)
                }
                let summaries = speaker == nil
                    ? try summaryCandidates(query: query, dateFrom: dateFrom, dateTo: dateTo) { terms(for: $0, in: Self.summaryTable) }
                    : [:]
                let meetings = context.meetingItems(turns: turns, summaries: summaries)
                items += meetings.items
                plans = meetings.plans
            }
            if kind.includes(.dictation), speaker == nil {
                items += try entryCandidates(kind: .dictation, table: Self.dictationTable, query: query, dateFrom: dateFrom, dateTo: dateTo, context: context) {
                    terms(for: $0, in: Self.dictationTable)
                }
            }
            if kind.includes(.writing), speaker == nil {
                items += try entryCandidates(kind: .writing, table: Self.writingTable, query: query, dateFrom: dateFrom, dateTo: dateTo, context: context) {
                    terms(for: $0, in: Self.writingTable)
                }
            }
            // Snippets only for items that can be returned; the order and
            // the counts come from the whole pool.
            var sorted = SearchOrdering.sorted(items, timeZone: timeZone)
            for position in sorted.indices.prefix(max(0, snippetItems)) where sorted[position].group.kind == .meeting {
                guard let plan = plans[sorted[position].group.filename] else { continue }
                sorted[position].group.snippets = context.meetingSnippets(plan) { words, summary, limit in
                    self.summarySearchSnippets(words: words, summary: summary, limit: limit)
                }
            }
            return WordSearchOutcome(items: sorted, presentTerms: present)
        }
    }

    // MARK: - Candidates (run inside queue.sync)

    private func meetingTurnCandidates(
        query: SearchQuery,
        speaker: String?,
        dateFrom: String?,
        dateTo: String?,
        terms: (Int64) -> Set<Int>
    ) throws -> [String: MeetingTurnCandidates] {
        guard let match = query.matchExpression(columns: Self.utteranceTable.columns) else { return [:] }
        var sql = """
            SELECT u.rowid, u.filename, u.speaker_name, u.utterance_start, u.text,
                   m.date, m.datetime, bm25(utterances_fts)
            FROM utterances_fts
            JOIN utterances u ON u.rowid = utterances_fts.rowid
            JOIN meetings m ON m.filename = u.filename
            WHERE utterances_fts MATCH ?
        """
        var bindings: [SQLBinding] = [.text(match)]
        if let speaker {
            let names = NameVariants.expandName(speaker)
            // Exact names or a substring ("Jenny" finds "Jenny Wen").
            let conditions = names.map { _ in "u.speaker_name COLLATE NOCASE = ?" }
                + names.map { _ in "u.speaker_name COLLATE NOCASE LIKE ?" }
            sql += " AND (\(conditions.joined(separator: " OR ")))"
            bindings += names.map { .text($0) } + names.map { .text("%\($0)%") }
        }
        appendDateFilter(column: "m.date", dateFrom: dateFrom, dateTo: dateTo, to: &sql, bindings: &bindings)
        sql += " ORDER BY rank LIMIT \(Self.maxWordCandidateRows)"

        var meetings: [String: MeetingTurnCandidates] = [:]
        try wordSearchRows(sql, bindings: bindings) { stmt in
            let rowID = sqlite3_column_int64(stmt, 0)
            let filename = colText(stmt, 1)
            let turn = MeetingTurnCandidates.Turn(
                position: rowID,
                terms: terms(rowID),
                strength: -sqlite3_column_double(stmt, 7),
                speaker: colText(stmt, 2),
                start: sqlite3_column_double(stmt, 3),
                text: colText(stmt, 4)
            )
            if meetings[filename] == nil {
                meetings[filename] = MeetingTurnCandidates(date: colText(stmt, 5), datetime: colText(stmt, 6), turns: [])
            }
            meetings[filename]?.turns.append(turn)
        }
        return meetings
    }

    private func summaryCandidates(
        query: SearchQuery,
        dateFrom: String?,
        dateTo: String?,
        terms: (Int64) -> Set<Int>
    ) throws -> [String: SummaryCandidate] {
        guard let match = query.matchExpression(columns: Self.summaryTable.columns) else { return [:] }
        var sql = """
            SELECT d.rowid, d.filename, d.title, d.attendees, d.decisions, d.action_items, d.open_questions,
                   m.date, m.datetime, bm25(meeting_summary_documents_fts, 8.0, 4.0, 6.0, 6.0, 6.0)
            FROM meeting_summary_documents_fts
            JOIN meeting_summary_documents d ON d.rowid = meeting_summary_documents_fts.rowid
            JOIN meetings m ON m.filename = d.filename
            WHERE meeting_summary_documents_fts MATCH ?
        """
        var bindings: [SQLBinding] = [.text(match)]
        appendDateFilter(column: "m.date", dateFrom: dateFrom, dateTo: dateTo, to: &sql, bindings: &bindings)
        sql += " ORDER BY rank LIMIT \(Self.maxWordCandidateRows)"

        var summaries: [String: SummaryCandidate] = [:]
        try wordSearchRows(sql, bindings: bindings) { stmt in
            let filename = colText(stmt, 1)
            summaries[filename] = SummaryCandidate(
                terms: terms(sqlite3_column_int64(stmt, 0)),
                strength: -sqlite3_column_double(stmt, 9),
                title: colText(stmt, 2),
                attendees: colText(stmt, 3),
                decisions: colText(stmt, 4),
                actionItems: colText(stmt, 5),
                openQuestions: colText(stmt, 6),
                date: colText(stmt, 7),
                datetime: colText(stmt, 8)
            )
        }
        return summaries
    }

    private func entryCandidates(
        kind: ContextKind,
        table: WordTable,
        query: SearchQuery,
        dateFrom: String?,
        dateTo: String?,
        context: WordScoringContext,
        terms: (Int64) -> Set<Int>
    ) throws -> [RankedSearchItem] {
        guard let match = query.matchExpression(columns: table.columns) else { return [] }
        let days = kind == .writing ? "writing_days" : "dictation_days"
        let delivery = kind == .writing ? "NULL" : "e.delivery"
        var sql = """
            SELECT e.rowid, e.filename, e.entry_id, e.title, e.created_at, e.text, e.source_app_name, \(delivery),
                   d.date, bm25(\(table.fts))
            FROM \(table.fts)
            JOIN \(table.content) e ON e.rowid = \(table.fts).rowid
            JOIN \(days) d ON d.filename = e.filename
            WHERE \(table.fts) MATCH ?
        """
        var bindings: [SQLBinding] = [.text(match)]
        appendDateFilter(column: "d.date", dateFrom: dateFrom, dateTo: dateTo, to: &sql, bindings: &bindings)
        sql += " ORDER BY rank LIMIT \(Self.maxWordCandidateRows)"

        var items: [RankedSearchItem] = []
        try wordSearchRows(sql, bindings: bindings) { stmt in
            let found = terms(sqlite3_column_int64(stmt, 0))
            let snippet = ContextSearchSnippet(
                text: colText(stmt, 5),
                speaker: nil,
                speakerId: nil,
                timestamp: nil,
                sourceAppName: colText(stmt, 6),
                delivery: colTextOptional(stmt, 7)
            )
            if let item = context.entryItem(
                kind: kind,
                filename: colText(stmt, 1),
                entryId: colText(stmt, 2),
                title: colText(stmt, 3),
                date: colText(stmt, 8),
                datetime: colText(stmt, 4),
                snippet: snippet,
                terms: found,
                strength: -sqlite3_column_double(stmt, 9)
            ) {
                items.append(item)
            }
        }
        return items
    }

    // MARK: - SQLite plumbing (run inside queue.sync)

    private func appendDateFilter(column: String, dateFrom: String?, dateTo: String?, to sql: inout String, bindings: inout [SQLBinding]) {
        if let dateFrom {
            sql += " AND \(column) >= ?"
            bindings.append(.text(dateFrom))
        }
        if let dateTo {
            sql += " AND \(column) <= ?"
            bindings.append(.text(dateTo))
        }
    }

    private func wordSearchRowIDs(table: WordTable, match: String) throws -> Set<Int64> {
        var rows: Set<Int64> = []
        try wordSearchRows("SELECT rowid FROM \(table.fts) WHERE \(table.fts) MATCH ?", bindings: [.text(match)]) { stmt in
            rows.insert(sqlite3_column_int64(stmt, 0))
        }
        return rows
    }

    private func wordSearchCount(_ sql: String, bindings: [SQLBinding]) throws -> Int {
        var count = 0
        try wordSearchRows(sql, bindings: bindings) { stmt in
            count = Int(sqlite3_column_int64(stmt, 0))
        }
        return count
    }

    private func wordSearchRows(_ sql: String, bindings: [SQLBinding], row: (OpaquePointer?) -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MCPIndexError.queryFailed(dbError())
        }
        defer { sqlite3_finalize(stmt) }
        for (index, binding) in bindings.enumerated() {
            bind(stmt: stmt, index: Int32(index + 1), value: binding)
        }
        while true {
            let status = sqlite3_step(stmt)
            if status == SQLITE_ROW {
                row(stmt)
            } else if status == SQLITE_DONE {
                return
            } else {
                throw MCPIndexError.queryFailed(dbError())
            }
        }
    }
}

// MARK: - Candidate shapes and item assembly

struct MeetingTurnCandidates {
    struct Turn {
        let position: Int64
        let terms: Set<Int>
        let strength: Double
        let speaker: String
        let start: Double
        let text: String
    }

    let date: String
    let datetime: String
    var turns: [Turn]
}

struct SummaryCandidate {
    let terms: Set<Int>
    let strength: Double
    let title: String
    let attendees: String
    let decisions: String
    let actionItems: String
    let openQuestions: String
    let date: String
    let datetime: String
}

/// What a meeting's snippets are built from, kept until the item is known to
/// be returned.
struct MeetingSnippetPlan {
    /// Matching turns in time order.
    let turns: [MeetingTurnCandidates.Turn]
    /// Positions of the matching turns inside the best transcript passage.
    let passagePositions: Set<Int64>
    let summary: SummaryCandidate?
    let summaryLeads: Bool
}

/// Turns candidate rows into ranked items. Pure: no SQLite.
struct WordScoringContext {
    typealias SummarySnippetBuilder = (_ words: [String], _ summary: SummaryCandidate, _ limit: Int) -> [SearchSnippet]

    let query: SearchQuery
    let weights: [Double]
    let snippetsPerItem: Int

    private func words(_ terms: Set<Int>) -> [String] {
        terms.sorted().map { query.terms[$0].word }
    }

    private func qualifies(_ terms: Set<Int>, share: Double) -> Bool {
        SearchScoring.qualifies(matched: terms, share: share, termCount: query.terms.count, requiresEveryTerm: query.requiresEveryTerm)
    }

    func entryItem(
        kind: ContextKind,
        filename: String,
        entryId: String,
        title: String,
        date: String,
        datetime: String,
        snippet: ContextSearchSnippet,
        terms: Set<Int>,
        strength: Double
    ) -> RankedSearchItem? {
        let share = SearchScoring.share(of: terms, weights: weights)
        guard qualifies(terms, share: share) else { return nil }
        let group = ContextSearchGroup(
            kind: kind, title: title, filename: filename, entryId: entryId, date: date, datetime: datetime,
            snippets: [snippet], score: SearchScoring.displayed(share), match: .words, matchedTerms: words(terms)
        )
        return RankedSearchItem(group: group, score: share, strength: strength)
    }

    /// Scores every meeting. Items come back without snippets; build them
    /// with `meetingSnippets` for the items that are returned.
    func meetingItems(
        turns: [String: MeetingTurnCandidates],
        summaries: [String: SummaryCandidate]
    ) -> (items: [RankedSearchItem], plans: [String: MeetingSnippetPlan]) {
        var items: [RankedSearchItem] = []
        var plans: [String: MeetingSnippetPlan] = [:]
        for filename in Set(turns.keys).union(summaries.keys) {
            let meeting = turns[filename]
            let summary = summaries[filename]
            let sortedTurns = (meeting?.turns ?? []).sorted { $0.position < $1.position }
            let transcript = SearchScoring.bestPassage(
                turns: sortedTurns.map { SearchScoring.Turn(position: $0.position, terms: $0.terms, strength: $0.strength) },
                weights: weights
            )
            let summaryShare = summary.map { SearchScoring.share(of: $0.terms, weights: weights) }
            // The summary leads when it scores at least as well: it is the
            // meeting's own short statement of what happened.
            let summaryLeads = summaryShare.map { $0 >= (transcript?.share ?? 0) } ?? false

            let share: Double
            let matched: Set<Int>
            var strength: Double
            if summaryLeads, let summary, let summaryShare {
                share = summaryShare
                matched = summary.terms
                strength = summary.strength
            } else if let transcript {
                share = transcript.share
                matched = transcript.terms
                strength = transcript.strength
            } else {
                continue
            }
            // Found in both the summary and the transcript: more evidence.
            if let transcript, let summary, let summaryShare, transcript.share == summaryShare {
                strength = transcript.strength + summary.strength
            }
            guard qualifies(matched, share: share) else { continue }

            let title = summary.map { Self.summaryTitle($0.title, filename: filename) }
                ?? TranscriptLoader.fallbackMeetingTitle(forFilename: filename)
            let group = ContextSearchGroup(
                kind: .meeting, title: title, filename: filename, entryId: nil,
                date: meeting?.date ?? summary?.date ?? "", datetime: meeting?.datetime ?? summary?.datetime ?? "",
                snippets: [], score: SearchScoring.displayed(share), match: .words, matchedTerms: words(matched)
            )
            items.append(RankedSearchItem(group: group, score: share, strength: strength))
            plans[filename] = MeetingSnippetPlan(
                turns: sortedTurns, passagePositions: Set(transcript?.positions ?? []), summary: summary, summaryLeads: summaryLeads
            )
        }
        return (items, plans)
    }

    /// The best passage first (summary or transcript window, in time order),
    /// then the other matching turns, at most `snippetsPerItem`.
    func meetingSnippets(_ plan: MeetingSnippetPlan, summarySnippets: SummarySnippetBuilder) -> [ContextSearchSnippet] {
        let limit = max(1, snippetsPerItem)
        let inPassage = plan.turns.filter { plan.passagePositions.contains($0.position) }
        let others = plan.turns
            .filter { !plan.passagePositions.contains($0.position) }
            .sorted { a, b in
                if a.terms.count != b.terms.count { return a.terms.count > b.terms.count }
                if a.strength != b.strength { return a.strength > b.strength }
                return a.position < b.position
            }
        let turnSnippets = (inPassage + others).map(Self.snippet)
        let summaryList = plan.summary.map { summarySnippets(words(Set(query.terms.indices)), $0, limit) } ?? []

        var snippets: [SearchSnippet]
        if plan.summaryLeads {
            snippets = Array(summaryList.prefix(turnSnippets.isEmpty ? limit : max(1, limit - 1)))
            snippets += turnSnippets.prefix(limit - snippets.count)
        } else {
            snippets = Array(inPassage.map(Self.snippet).prefix(summaryList.isEmpty ? limit : max(1, limit - 1)))
            snippets += summaryList.prefix(min(1, limit - snippets.count))
            let used = Set(snippets.map { "\($0.timestamp)\u{1}\($0.text)" })
            snippets += turnSnippets.filter { !used.contains("\($0.timestamp)\u{1}\($0.text)") }.prefix(limit - snippets.count)
        }
        return snippets.map {
            ContextSearchSnippet(text: $0.text, speaker: $0.speaker, speakerId: $0.speakerId, timestamp: $0.timestamp, sourceAppName: nil, delivery: nil)
        }
    }

    private static func snippet(_ turn: MeetingTurnCandidates.Turn) -> SearchSnippet {
        let seconds = Int(turn.start)
        return SearchSnippet(speaker: turn.speaker, speakerId: nil, timestamp: String(format: "%d:%02d", seconds / 60, seconds % 60), text: turn.text)
    }

    /// The indexed summary `title` column holds the title, then the prose
    /// summary on the next line.
    private static func summaryTitle(_ column: String, filename: String) -> String {
        let title = column.split(separator: "\n", maxSplits: 1).first.map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? TranscriptLoader.fallbackMeetingTitle(forFilename: filename) : title
    }
}
