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
    /// Indexes of query terms found in a large share of the rows in scope.
    var commonTerms: Set<Int> = []
    /// Filler or common words only, so an item had to hold every term.
    var requiresEveryTerm = false
    /// False when the filters left nothing to search: a speaker filter only
    /// applies to meeting turns, so with dictation or writing alone nothing ran.
    var searched = true
}

// Word search across meetings (transcript turns, summary documents and named
// speaker labels), dictation and writing, scored on one scale (see
// SearchScoring). One FTS5 lookup per term and table gives each term's rows
// and its library-wide document frequency; one filtered OR query per table
// gives the in-scope candidates with their relevance. Runs on `queue` inside
// one read transaction, so a reindex by another process between those
// statements can't split a reply across two versions of the index.

extension TranscriptIndex {
    /// Cap on candidate rows read per table, strongest first. Personal-scale
    /// libraries stay far below it.
    static let maxWordCandidateRows = 50_000

    private struct WordTable {
        let fts: String
        let content: String
        /// FTS5 columns words are matched against; nil means every column.
        /// Speaker labels and app names are left out so "you" or an app name
        /// can't match whole tables; named speakers are matched separately.
        let columns: [String]?
    }

    private static let utteranceTable = WordTable(fts: "utterances_fts", content: "utterances", columns: ["text"])
    private static let summaryTable = WordTable(fts: "meeting_summary_documents_fts", content: "meeting_summary_documents", columns: nil)
    private static let dictationTable = WordTable(fts: "dictation_entries_fts", content: "dictation_entries", columns: ["text", "title"])
    private static let writingTable = WordTable(fts: "writing_entries_fts", content: "writing_entries", columns: ["text", "title"])

    /// Labels that name nobody in particular ("You", "Speaker 3", "Unknown")
    /// never match a query word.
    private static let namedSpeakerCondition = """
        u.speaker_name NOT LIKE 'Speaker %' \
        AND lower(trim(u.speaker_name)) NOT IN ('', 'you', 'me', 'unknown', 'speaker', 'unknown speaker')
        """

    func wordSearch(
        query: SearchQuery,
        speaker: String?,
        kind: ContextKind,
        dateFrom: String?,
        dateTo: String?,
        snippetsPerItem: Int = 3,
        // nil prepares every meeting for selection after meaning ranking.
        snippetItems: Int? = 50,
        timeZone: TimeZone = .current,
        enabledKinds: Set<ContextKind> = [.meeting, .dictation, .writing]
    ) throws -> WordSearchOutcome {
        let meetingsEnabled = enabledKinds.contains(.meeting)
        let dictationsEnabled = enabledKinds.contains(.dictation)
        let writingEnabled = enabledKinds.contains(.writing)
        let includeMeetings = kind.includes(.meeting) && meetingsEnabled
        let includeDictations = kind.includes(.dictation) && dictationsEnabled
        let includeWriting = kind.includes(.writing) && writingEnabled
        let scope: [(table: WordTable, enabled: Bool, inScope: Bool)] = [
            (Self.utteranceTable, meetingsEnabled, includeMeetings),
            (Self.summaryTable, meetingsEnabled, includeMeetings && speaker == nil),
            (Self.dictationTable, dictationsEnabled, includeDictations && speaker == nil),
            (Self.writingTable, writingEnabled, includeWriting && speaker == nil),
        ]
        let searchesAnything = scope.contains { $0.inScope }
        guard !query.isEmpty, searchesAnything else {
            return WordSearchOutcome(items: [], presentTerms: [], requiresEveryTerm: query.requiresEveryTerm, searched: searchesAnything)
        }
        let labelsInScope = includeMeetings && speaker == nil
        return try queue.sync {
            try inReadTransaction {
                // Enabled-library weights, whatever the query filters, so scores
                // mean the same thing in every scope without leaking disabled
                // sources into IDF frequencies.
                var totalRows = 0
                var rowsInScope = 0
                var libraryFrequency = [Int](repeating: 0, count: query.terms.count)
                var scopeFrequency = [Int](repeating: 0, count: query.terms.count)
                var termRows: [String: [Set<Int64>]] = [:]
                for (table, enabled, inScope) in scope where enabled {
                    let rows = try wordSearchCount("SELECT COUNT(*) FROM \(table.content)", bindings: [])
                    totalRows += rows
                    if inScope { rowsInScope += rows }
                    var sets: [Set<Int64>] = []
                    for index in query.terms.indices {
                        let match = query.matchExpression(forTermAt: index, columns: table.columns)
                        if inScope {
                            let found = try wordSearchRowIDs(table: table, match: match)
                            libraryFrequency[index] += found.count
                            scopeFrequency[index] += found.count
                            sets.append(found)
                        } else {
                            libraryFrequency[index] += try wordSearchCount(
                                "SELECT COUNT(*) FROM \(table.fts) WHERE \(table.fts) MATCH ?", bindings: [.text(match)]
                            )
                        }
                    }
                    if inScope { termRows[table.fts] = sets }
                }

                // A meeting's named speakers count as one more row of it (only when Meetings is enabled).
                var labels: [String: SpeakerLabelMatch] = [:]
                if meetingsEnabled {
                    let meetingRows = try wordSearchCount("SELECT COUNT(*) FROM meetings", bindings: [])
                    totalRows += meetingRows
                    if labelsInScope { rowsInScope += meetingRows }
                    for index in query.terms.indices {
                        let found = try speakerLabelMeetings(match: query.matchExpression(forTermAt: index, columns: ["speaker_name"]))
                        libraryFrequency[index] += found.count
                        guard labelsInScope else { continue }
                        scopeFrequency[index] += found.count
                        for (filename, hit) in found where Self.date(hit.date, isWithin: dateFrom, dateTo) {
                            labels[filename, default: SpeakerLabelMatch(date: hit.date, datetime: hit.datetime, terms: [], speakers: [])]
                                .terms.insert(index)
                            labels[filename]?.speakers.formUnion(hit.speakers)
                        }
                    }
                }

                func terms(for rowID: Int64, in table: WordTable) -> Set<Int> {
                    guard let sets = termRows[table.fts] else { return [] }
                    var found: Set<Int> = []
                    for (index, rows) in sets.enumerated() where rows.contains(rowID) { found.insert(index) }
                    return found
                }

                var turns: [String: MeetingTurnCandidates] = [:]
                var summaries: [String: SummaryCandidate] = [:]
                var entries: [EntryCandidate] = []
                if includeMeetings {
                    turns = try meetingTurnCandidates(query: query, speaker: speaker, dateFrom: dateFrom, dateTo: dateTo) {
                        terms(for: $0, in: Self.utteranceTable)
                    }
                    if speaker == nil {
                        summaries = try summaryCandidates(query: query, dateFrom: dateFrom, dateTo: dateTo) { terms(for: $0, in: Self.summaryTable) }
                    }
                }
                if includeDictations, speaker == nil {
                    entries += try entryCandidates(kind: .dictation, table: Self.dictationTable, query: query, dateFrom: dateFrom, dateTo: dateTo) {
                        terms(for: $0, in: Self.dictationTable)
                    }
                }
                if includeWriting, speaker == nil {
                    entries += try entryCandidates(kind: .writing, table: Self.writingTable, query: query, dateFrom: dateFrom, dateTo: dateTo) {
                        terms(for: $0, in: Self.writingTable)
                    }
                }

                var present: Set<Int> = []
                for meeting in turns.values { for turn in meeting.turns { present.formUnion(turn.terms) } }
                for summary in summaries.values { present.formUnion(summary.terms) }
                for entry in entries { present.formUnion(entry.terms) }
                for label in labels.values { present.formUnion(label.terms) }

                let common = Set(query.terms.indices.filter {
                    SearchScoring.isCommon(documentFrequency: scopeFrequency[$0], rowsInScope: rowsInScope)
                })
                let profile = TermProfile(
                    libraryWeights: libraryFrequency.map { SearchScoring.weight(documentFrequency: $0, totalRows: totalRows) },
                    present: present,
                    common: common,
                    fellBackToFiller: query.requiresEveryTerm
                )
                let context = WordScoringContext(query: query, profile: profile, snippetsPerItem: snippetsPerItem)
                let meetings = context.meetingItems(turns: turns, summaries: summaries, labels: labels)

                // Snippets only for items that can be returned; the order and
                // the counts come from the whole pool.
                var sorted = SearchOrdering.sorted(meetings.items + entries.compactMap(context.entryItem), timeZone: timeZone)
                for position in sorted.indices.prefix(max(0, snippetItems ?? sorted.count)) where sorted[position].group.kind == .meeting {
                    let filename = sorted[position].group.filename
                    guard let plan = meetings.plans[filename] else { continue }
                    let speakerTurns = plan.labelSpeakers.isEmpty
                        ? []
                        : try firstTurns(of: plan.labelSpeakers, in: filename, limit: max(1, snippetsPerItem))
                    // Speaker rows come from this transaction even when the
                    // caller formats them after reading the live file stamps.
                    let snippets = context.meetingSnippetRenderer(
                        plan, speakerTurns: speakerTurns, summarySnippets: Self.summarySearchSnippets
                    )
                    if snippetItems == nil {
                        sorted[position].deferredMeetingSnippets = snippets
                    } else {
                        sorted[position].group.snippets = snippets()
                    }
                }
                return WordSearchOutcome(
                    items: sorted, presentTerms: present, commonTerms: common, requiresEveryTerm: profile.requiresEveryTerm
                )
            }
        }
    }

    private static func date(_ date: String, isWithin from: String?, _ to: String?) -> Bool {
        if let from, date < from { return false }
        if let to, date > to { return false }
        return true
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
        terms: (Int64) -> Set<Int>
    ) throws -> [EntryCandidate] {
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

        var entries: [EntryCandidate] = []
        try wordSearchRows(sql, bindings: bindings) { stmt in
            entries.append(EntryCandidate(
                kind: kind,
                filename: colText(stmt, 1),
                entryId: colText(stmt, 2),
                title: colText(stmt, 3),
                date: colText(stmt, 8),
                datetime: colText(stmt, 4),
                snippet: ContextSearchSnippet(
                    text: colText(stmt, 5),
                    speaker: nil,
                    speakerId: nil,
                    timestamp: nil,
                    sourceAppName: colText(stmt, 6),
                    delivery: colTextOptional(stmt, 7)
                ),
                terms: terms(sqlite3_column_int64(stmt, 0)),
                strength: -sqlite3_column_double(stmt, 9)
            ))
        }
        return entries
    }

    /// Meetings with a named speaker whose label matches, library-wide.
    private func speakerLabelMeetings(match: String) throws -> [String: (date: String, datetime: String, speakers: Set<String>)] {
        let sql = """
            SELECT u.filename, u.speaker_name, m.date, m.datetime
            FROM utterances_fts
            JOIN utterances u ON u.rowid = utterances_fts.rowid
            JOIN meetings m ON m.filename = u.filename
            WHERE utterances_fts MATCH ? AND \(Self.namedSpeakerCondition)
            GROUP BY u.filename, u.speaker_name
        """
        var meetings: [String: (date: String, datetime: String, speakers: Set<String>)] = [:]
        try wordSearchRows(sql, bindings: [.text(match)]) { stmt in
            let filename = colText(stmt, 0)
            meetings[filename, default: (date: colText(stmt, 2), datetime: colText(stmt, 3), speakers: [])].speakers.insert(colText(stmt, 1))
        }
        return meetings
    }

    /// A speaker's first turns in one meeting, for a meeting matched only by
    /// that speaker's name.
    private func firstTurns(of speakers: [String], in filename: String, limit: Int) throws -> [MeetingTurnCandidates.Turn] {
        let placeholders = speakers.map { _ in "?" }.joined(separator: ", ")
        let sql = """
            SELECT rowid, speaker_name, utterance_start, text FROM utterances
            WHERE filename = ? AND speaker_name IN (\(placeholders))
            ORDER BY rowid LIMIT \(limit)
        """
        var turns: [MeetingTurnCandidates.Turn] = []
        try wordSearchRows(sql, bindings: [.text(filename)] + speakers.map { .text($0) }) { stmt in
            turns.append(MeetingTurnCandidates.Turn(
                position: sqlite3_column_int64(stmt, 0), terms: [], strength: 0,
                speaker: colText(stmt, 1), start: sqlite3_column_double(stmt, 2), text: colText(stmt, 3)
            ))
        }
        return turns
    }

    // MARK: - SQLite plumbing (run inside queue.sync)

    /// Runs `body` in one deferred read transaction that always ends, also
    /// when `body` throws. Inside an open transaction it just runs `body`.
    private func inReadTransaction<T>(_ body: () throws -> T) throws -> T {
        guard sqlite3_get_autocommit(db) != 0 else { return try body() }
        try sqlExecOrThrow(db: db, sql: "BEGIN DEFERRED")
        defer {
            if sqlite3_exec(db, "COMMIT", nil, nil, nil) != SQLITE_OK {
                sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            }
        }
        return try body()
    }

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
