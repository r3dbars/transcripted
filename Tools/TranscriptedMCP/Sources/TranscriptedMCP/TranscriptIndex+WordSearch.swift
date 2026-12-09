import Foundation
import SQLite3
import TranscriptedCaptureKit

/// Every word match for one query in one scope, already ordered. The pool is
/// every qualifying item, so the requested count only cuts it and never
/// changes the order at the top.
struct WordSearchOutcome {
    let items: [RankedSearchItem]
    /// Indexes of query terms found in at least one in-scope row.
    let presentTerms: TermMask
    /// Indexes of query terms found in a large share of the rows in scope.
    var commonTerms: TermMask = .empty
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
                // Read table row counts up front: needed for library/scope IDF
                // totals AND lets candidate queries skip FTS5's expensive
                // `ORDER BY rank` pre-sort whenever the table cannot exceed
                // `maxWordCandidateRows` (50,000).
                let utteranceRows = meetingsEnabled ? try wordSearchCount("SELECT COUNT(*) FROM \(Self.utteranceTable.content)", bindings: []) : 0
                let summaryRows = meetingsEnabled ? try wordSearchCount("SELECT COUNT(*) FROM \(Self.summaryTable.content)", bindings: []) : 0
                let dictationRows = dictationsEnabled ? try wordSearchCount("SELECT COUNT(*) FROM \(Self.dictationTable.content)", bindings: []) : 0
                let writingRows = writingEnabled ? try wordSearchCount("SELECT COUNT(*) FROM \(Self.writingTable.content)", bindings: []) : 0

                // Run filtered candidate queries first so per-term FTS scans only
                // record UInt16 term bitmasks for actual candidate rowIDs (and
                // degrade to SELECT COUNT(*) when a table has no candidates).
                var turns: [String: MeetingTurnCandidates] = [:]
                var utteranceMasks = RowTermMasks()
                var summaries: [String: SummaryCandidate] = [:]
                var summaryRowIDByFile: [String: Int64] = [:]
                var summaryMasks = RowTermMasks()
                var dictationEntries: [EntryCandidate] = []
                var dictationRowIDs: [Int64] = []
                var dictationMasks = RowTermMasks()
                var writingEntries: [EntryCandidate] = []
                var writingRowIDs: [Int64] = []
                var writingMasks = RowTermMasks()

                if includeMeetings {
                    let result = try meetingTurnCandidates(
                        query: query, speaker: speaker, dateFrom: dateFrom, dateTo: dateTo,
                        needsRankLimit: utteranceRows > Self.maxWordCandidateRows
                    )
                    turns = result.meetings
                    utteranceMasks = result.masks
                    if speaker == nil {
                        let summaryResult = try summaryCandidates(
                            query: query, dateFrom: dateFrom, dateTo: dateTo,
                            needsRankLimit: summaryRows > Self.maxWordCandidateRows
                        )
                        summaries = summaryResult.summaries
                        summaryRowIDByFile = summaryResult.rowIDByFile
                        summaryMasks = summaryResult.masks
                    }
                }
                if includeDictations, speaker == nil {
                    let result = try entryCandidates(
                        kind: .dictation, table: Self.dictationTable, query: query,
                        dateFrom: dateFrom, dateTo: dateTo,
                        needsRankLimit: dictationRows > Self.maxWordCandidateRows
                    )
                    dictationEntries = result.entries
                    dictationRowIDs = result.rowIDs
                    dictationMasks = result.masks
                }
                if includeWriting, speaker == nil {
                    let result = try entryCandidates(
                        kind: .writing, table: Self.writingTable, query: query,
                        dateFrom: dateFrom, dateTo: dateTo,
                        needsRankLimit: writingRows > Self.maxWordCandidateRows
                    )
                    writingEntries = result.entries
                    writingRowIDs = result.rowIDs
                    writingMasks = result.masks
                }

                // Enabled-library weights, whatever the query filters, so scores
                // mean the same thing in every scope without leaking disabled
                // sources into IDF frequencies.
                var totalRows = 0
                var rowsInScope = 0
                var libraryFrequency = [Int](repeating: 0, count: query.terms.count)
                var scopeFrequency = [Int](repeating: 0, count: query.terms.count)
                let singleTerm = query.terms.count == 1

                func scanTable(
                    _ table: WordTable,
                    rows: Int,
                    inScope: Bool,
                    masks: inout RowTermMasks
                ) throws {
                    totalRows += rows
                    if inScope { rowsInScope += rows }
                    for index in query.terms.indices {
                        let match = query.matchExpression(forTermAt: index, columns: table.columns)
                        if !inScope || masks.isEmpty || singleTerm {
                            let count = try wordSearchCount(
                                "SELECT COUNT(*) FROM \(table.fts) WHERE \(table.fts) MATCH ?",
                                bindings: [.text(match)]
                            )
                            libraryFrequency[index] += count
                            if inScope { scopeFrequency[index] += count }
                        } else {
                            let bit: UInt16 = 1 << UInt16(index)
                            let count = try wordSearchMarkRowIDs(table: table, match: match, bit: bit, masks: &masks)
                            libraryFrequency[index] += count
                            scopeFrequency[index] += count
                        }
                    }
                }

                if meetingsEnabled {
                    try scanTable(Self.utteranceTable, rows: utteranceRows, inScope: includeMeetings, masks: &utteranceMasks)
                    try scanTable(Self.summaryTable, rows: summaryRows, inScope: includeMeetings && speaker == nil, masks: &summaryMasks)
                }
                if dictationsEnabled {
                    try scanTable(Self.dictationTable, rows: dictationRows, inScope: includeDictations && speaker == nil, masks: &dictationMasks)
                }
                if writingEnabled {
                    try scanTable(Self.writingTable, rows: writingRows, inScope: includeWriting && speaker == nil, masks: &writingMasks)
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
                            labels[filename, default: SpeakerLabelMatch(date: hit.date, datetime: hit.datetime, terms: .empty, speakers: [])]
                                .terms.insert(index)
                            labels[filename]?.speakers.formUnion(hit.speakers)
                        }
                    }
                }

                let singleTermMask = TermMask(bits: 1)
                var present = TermMask.empty

                if !turns.isEmpty {
                    for filename in turns.keys {
                        guard var meeting = turns[filename] else { continue }
                        for idx in meeting.turns.indices {
                            let mask = singleTerm ? singleTermMask : TermMask(bits: utteranceMasks.mask(for: meeting.turns[idx].position))
                            meeting.turns[idx].terms = mask
                            present.formUnion(mask)
                        }
                        turns[filename] = meeting
                    }
                }
                if !summaries.isEmpty {
                    for (filename, rowID) in summaryRowIDByFile {
                        guard var summary = summaries[filename] else { continue }
                        let mask = singleTerm ? singleTermMask : TermMask(bits: summaryMasks.mask(for: rowID))
                        summary.terms = mask
                        present.formUnion(mask)
                        summaries[filename] = summary
                    }
                }
                for idx in dictationEntries.indices {
                    let mask = singleTerm ? singleTermMask : TermMask(bits: dictationMasks.mask(for: dictationRowIDs[idx]))
                    dictationEntries[idx].terms = mask
                    present.formUnion(mask)
                }
                for idx in writingEntries.indices {
                    let mask = singleTerm ? singleTermMask : TermMask(bits: writingMasks.mask(for: writingRowIDs[idx]))
                    writingEntries[idx].terms = mask
                    present.formUnion(mask)
                }
                let entries = dictationEntries + writingEntries
                for label in labels.values { present.formUnion(label.terms) }

                var common = TermMask.empty
                for index in query.terms.indices where SearchScoring.isCommon(documentFrequency: scopeFrequency[index], rowsInScope: rowsInScope) {
                    common.insert(index)
                }
                let profile = TermProfile(
                    libraryWeights: libraryFrequency.map { SearchScoring.weight(documentFrequency: $0, totalRows: totalRows) },
                    present: present,
                    common: common,
                    fellBackToFiller: query.requiresEveryTerm
                )
                let context = WordScoringContext(query: query, profile: profile, snippetsPerItem: snippetsPerItem)
                let meetings = context.meetingItems(turns: turns, summaries: summaries, labels: labels)

                // Two-phase hydration: Phase 1 scored all candidates without
                // reading full text payloads (`u.text`, `e.text`, summary body
                // columns). Hydrate full text only for the prefix that can be
                // shown, inside this same deferred read transaction.
                var sorted = SearchOrdering.sorted(meetings.items + entries.compactMap(context.entryItem), timeZone: timeZone)
                let hydrateLimit = max(0, snippetItems ?? sorted.count)
                let hydrateSlice = sorted.indices.prefix(hydrateLimit)

                var dictationByRowID: [Int64: Int] = [:]
                var writingByRowID: [Int64: Int] = [:]
                var turnRowIDsToHydrate: [Int64] = []
                var summaryRowIDsToHydrate: [Int64] = []
                for position in hydrateSlice {
                    switch sorted[position].group.kind {
                    case .dictation:
                        if let rowID = sorted[position].entryRowID { dictationByRowID[rowID] = position }
                    case .writing:
                        if let rowID = sorted[position].entryRowID { writingByRowID[rowID] = position }
                    case .meeting:
                        let filename = sorted[position].group.filename
                        if let plan = meetings.plans[filename] {
                            turnRowIDsToHydrate.append(contentsOf: plan.turns.map(\.position))
                            if plan.summary != nil, let summaryRowID = summaryRowIDByFile[filename] {
                                summaryRowIDsToHydrate.append(summaryRowID)
                            }
                        }
                    case .all:
                        break
                    }
                }

                try hydrateEntryTexts(table: "dictation_entries", positionsByRowID: dictationByRowID, sorted: &sorted)
                try hydrateEntryTexts(table: "writing_entries", positionsByRowID: writingByRowID, sorted: &sorted)
                let utteranceTexts = try fetchRowTexts(table: "utterances", rowIDs: turnRowIDsToHydrate)
                let summaryColumnsByRowID = try fetchSummaryColumns(rowIDs: summaryRowIDsToHydrate)

                for position in hydrateSlice where sorted[position].group.kind == .meeting {
                    let filename = sorted[position].group.filename
                    guard let plan = meetings.plans[filename] else { continue }
                    let hydratedTurns = plan.turns.map { turn in
                        MeetingTurnCandidates.Turn(
                            position: turn.position,
                            terms: turn.terms,
                            strength: turn.strength,
                            speaker: turn.speaker,
                            start: turn.start,
                            text: utteranceTexts[turn.position] ?? turn.text
                        )
                    }
                    let hydratedSummary: SummaryCandidate? = plan.summary.map { summary in
                        if let rowID = summaryRowIDByFile[filename], let cols = summaryColumnsByRowID[rowID] {
                            return SummaryCandidate(
                                terms: summary.terms,
                                strength: summary.strength,
                                title: cols.title,
                                attendees: cols.attendees,
                                decisions: cols.decisions,
                                actionItems: cols.actionItems,
                                openQuestions: cols.openQuestions,
                                date: summary.date,
                                datetime: summary.datetime
                            )
                        }
                        return summary
                    }
                    let hydratedPlan = MeetingSnippetPlan(
                        turns: hydratedTurns,
                        passagePositions: plan.passagePositions,
                        summary: hydratedSummary,
                        summaryLeads: plan.summaryLeads,
                        labelSpeakers: plan.labelSpeakers
                    )
                    let speakerTurns = hydratedPlan.labelSpeakers.isEmpty
                        ? []
                        : try firstTurns(of: hydratedPlan.labelSpeakers, in: filename, limit: max(1, snippetsPerItem))
                    // Speaker rows come from this transaction even when the
                    // caller formats them after reading the live file stamps.
                    let snippets = context.meetingSnippetRenderer(
                        hydratedPlan, speakerTurns: speakerTurns, summarySnippets: Self.summarySearchSnippets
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

    /// Compact rowID -> UInt16 term-bitmask map restricted to candidate rowIDs.
    /// Uses a dense flat array when the candidate rowID span is compact (zero
    /// hashing in the per-term FTS scan), falling back to a pre-seeded dictionary.
    private struct RowTermMasks {
        private static let maxDenseSpan: Int64 = 200_000
        private var minRowID: Int64 = .max
        private var maxRowID: Int64 = .min
        private var dense: [UInt16] = []
        private var sparse: [Int64: UInt16] = [:]
        private var useDense = false
        private(set) var isEmpty = true

        init() {}

        init(rowIDs: [Int64]) {
            guard !rowIDs.isEmpty else { return }
            isEmpty = false
            var lo = Int64.max
            var hi = Int64.min
            for id in rowIDs {
                if id < lo { lo = id }
                if id > hi { hi = id }
            }
            minRowID = lo
            maxRowID = hi
            let span = hi &- lo
            if lo >= 0, span >= 0, span < Self.maxDenseSpan {
                useDense = true
                dense = [UInt16](repeating: 0, count: Int(span) + 1)
            } else {
                useDense = false
                sparse.reserveCapacity(rowIDs.count)
                for id in rowIDs { sparse[id] = 0 }
            }
        }

        @inline(__always)
        mutating func mark(_ rowID: Int64, bit: UInt16) {
            guard rowID >= minRowID, rowID <= maxRowID else { return }
            if useDense {
                dense[Int(rowID &- minRowID)] |= bit
            } else if let idx = sparse.index(forKey: rowID) {
                sparse.values[idx] |= bit
            }
        }

        @inline(__always)
        func mask(for rowID: Int64) -> UInt16 {
            guard !isEmpty, rowID >= minRowID, rowID <= maxRowID else { return 0 }
            if useDense {
                return dense[Int(rowID &- minRowID)]
            }
            return sparse[rowID] ?? 0
        }
    }

    private func meetingTurnCandidates(
        query: SearchQuery,
        speaker: String?,
        dateFrom: String?,
        dateTo: String?,
        needsRankLimit: Bool
    ) throws -> (meetings: [String: MeetingTurnCandidates], masks: RowTermMasks) {
        guard let match = query.matchExpression(columns: Self.utteranceTable.columns) else { return ([:], RowTermMasks()) }
        var sql = """
            SELECT u.rowid, u.filename, u.speaker_name, u.utterance_start,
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
        if needsRankLimit {
            sql += " ORDER BY rank LIMIT \(Self.maxWordCandidateRows)"
        }

        var meetings: [String: MeetingTurnCandidates] = [:]
        var rowIDs: [Int64] = []
        try wordSearchRows(sql, bindings: bindings) { stmt in
            let rowID = sqlite3_column_int64(stmt, 0)
            rowIDs.append(rowID)
            let filename = colText(stmt, 1)
            let turn = MeetingTurnCandidates.Turn(
                position: rowID,
                terms: .empty,
                strength: -sqlite3_column_double(stmt, 6),
                speaker: colText(stmt, 2),
                start: sqlite3_column_double(stmt, 3),
                text: ""
            )
            if meetings[filename] == nil {
                meetings[filename] = MeetingTurnCandidates(date: colText(stmt, 4), datetime: colText(stmt, 5), turns: [])
            }
            meetings[filename]?.turns.append(turn)
        }
        return (meetings, RowTermMasks(rowIDs: rowIDs))
    }

    private func summaryCandidates(
        query: SearchQuery,
        dateFrom: String?,
        dateTo: String?,
        needsRankLimit: Bool
    ) throws -> (summaries: [String: SummaryCandidate], rowIDByFile: [String: Int64], masks: RowTermMasks) {
        guard let match = query.matchExpression(columns: Self.summaryTable.columns) else { return ([:], [:], RowTermMasks()) }
        var sql = """
            SELECT d.rowid, d.filename,
                   CASE WHEN instr(d.title, char(10)) > 0 THEN substr(d.title, 1, instr(d.title, char(10)) - 1) ELSE d.title END,
                   m.date, m.datetime, bm25(meeting_summary_documents_fts, 8.0, 4.0, 6.0, 6.0, 6.0)
            FROM meeting_summary_documents_fts
            JOIN meeting_summary_documents d ON d.rowid = meeting_summary_documents_fts.rowid
            JOIN meetings m ON m.filename = d.filename
            WHERE meeting_summary_documents_fts MATCH ?
        """
        var bindings: [SQLBinding] = [.text(match)]
        appendDateFilter(column: "m.date", dateFrom: dateFrom, dateTo: dateTo, to: &sql, bindings: &bindings)
        if needsRankLimit {
            sql += " ORDER BY rank LIMIT \(Self.maxWordCandidateRows)"
        }

        var summaries: [String: SummaryCandidate] = [:]
        var rowIDByFile: [String: Int64] = [:]
        var rowIDs: [Int64] = []
        try wordSearchRows(sql, bindings: bindings) { stmt in
            let rowID = sqlite3_column_int64(stmt, 0)
            let filename = colText(stmt, 1)
            rowIDs.append(rowID)
            rowIDByFile[filename] = rowID
            summaries[filename] = SummaryCandidate(
                terms: .empty,
                strength: -sqlite3_column_double(stmt, 5),
                title: colText(stmt, 2),
                attendees: "",
                decisions: "",
                actionItems: "",
                openQuestions: "",
                date: colText(stmt, 3),
                datetime: colText(stmt, 4)
            )
        }
        return (summaries, rowIDByFile, RowTermMasks(rowIDs: rowIDs))
    }

    private func entryCandidates(
        kind: ContextKind,
        table: WordTable,
        query: SearchQuery,
        dateFrom: String?,
        dateTo: String?,
        needsRankLimit: Bool
    ) throws -> (entries: [EntryCandidate], rowIDs: [Int64], masks: RowTermMasks) {
        guard let match = query.matchExpression(columns: table.columns) else { return ([], [], RowTermMasks()) }
        let days = kind == .writing ? "writing_days" : "dictation_days"
        let delivery = kind == .writing ? "NULL" : "e.delivery"
        var sql = """
            SELECT e.rowid, e.filename, e.entry_id, e.title, e.created_at, length(e.text), e.source_app_name, \(delivery),
                   d.date, bm25(\(table.fts))
            FROM \(table.fts)
            JOIN \(table.content) e ON e.rowid = \(table.fts).rowid
            JOIN \(days) d ON d.filename = e.filename
            WHERE \(table.fts) MATCH ?
        """
        var bindings: [SQLBinding] = [.text(match)]
        appendDateFilter(column: "d.date", dateFrom: dateFrom, dateTo: dateTo, to: &sql, bindings: &bindings)
        if needsRankLimit {
            sql += " ORDER BY rank LIMIT \(Self.maxWordCandidateRows)"
        }

        var entries: [EntryCandidate] = []
        var rowIDs: [Int64] = []
        try wordSearchRows(sql, bindings: bindings) { stmt in
            let rowID = sqlite3_column_int64(stmt, 0)
            rowIDs.append(rowID)
            entries.append(EntryCandidate(
                kind: kind,
                filename: colText(stmt, 1),
                entryId: colText(stmt, 2),
                title: colText(stmt, 3),
                date: colText(stmt, 8),
                datetime: colText(stmt, 4),
                snippet: ContextSearchSnippet(
                    text: "",
                    speaker: nil,
                    speakerId: nil,
                    timestamp: nil,
                    sourceAppName: colText(stmt, 6),
                    delivery: colTextOptional(stmt, 7)
                ),
                terms: .empty,
                strength: -sqlite3_column_double(stmt, 9),
                rowID: rowID,
                textLength: Int(sqlite3_column_int64(stmt, 5))
            ))
        }
        return (entries, rowIDs, RowTermMasks(rowIDs: rowIDs))
    }

    private static let hydrationBatchSize = 500

    private func hydrateEntryTexts(
        table: String,
        positionsByRowID: [Int64: Int],
        sorted: inout [RankedSearchItem]
    ) throws {
        guard !positionsByRowID.isEmpty else { return }
        let texts = try fetchRowTexts(table: table, rowIDs: Array(positionsByRowID.keys))
        for (rowID, position) in positionsByRowID {
            guard let text = texts[rowID], !sorted[position].group.snippets.isEmpty else { continue }
            sorted[position].group.snippets[0].text = text
        }
    }

    private func fetchRowTexts(table: String, rowIDs: [Int64]) throws -> [Int64: String] {
        guard !rowIDs.isEmpty else { return [:] }
        var result: [Int64: String] = [:]
        result.reserveCapacity(rowIDs.count)
        var offset = 0
        while offset < rowIDs.count {
            let end = min(offset + Self.hydrationBatchSize, rowIDs.count)
            let chunk = rowIDs[offset..<end]
            offset = end
            let placeholders = chunk.map { _ in "?" }.joined(separator: ", ")
            let sql = "SELECT rowid, text FROM \(table) WHERE rowid IN (\(placeholders))"
            let bindings = chunk.map { SQLBinding.int(Int($0)) }
            try wordSearchRows(sql, bindings: bindings) { stmt in
                result[sqlite3_column_int64(stmt, 0)] = colText(stmt, 1)
            }
        }
        return result
    }

    private struct HydratedSummaryColumns {
        let title: String
        let attendees: String
        let decisions: String
        let actionItems: String
        let openQuestions: String
    }

    private func fetchSummaryColumns(rowIDs: [Int64]) throws -> [Int64: HydratedSummaryColumns] {
        guard !rowIDs.isEmpty else { return [:] }
        var result: [Int64: HydratedSummaryColumns] = [:]
        result.reserveCapacity(rowIDs.count)
        var offset = 0
        while offset < rowIDs.count {
            let end = min(offset + Self.hydrationBatchSize, rowIDs.count)
            let chunk = rowIDs[offset..<end]
            offset = end
            let placeholders = chunk.map { _ in "?" }.joined(separator: ", ")
            let sql = """
                SELECT rowid, title, attendees, decisions, action_items, open_questions
                FROM meeting_summary_documents WHERE rowid IN (\(placeholders))
            """
            let bindings = chunk.map { SQLBinding.int(Int($0)) }
            try wordSearchRows(sql, bindings: bindings) { stmt in
                result[sqlite3_column_int64(stmt, 0)] = HydratedSummaryColumns(
                    title: colText(stmt, 1),
                    attendees: colText(stmt, 2),
                    decisions: colText(stmt, 3),
                    actionItems: colText(stmt, 4),
                    openQuestions: colText(stmt, 5)
                )
            }
        }
        return result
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
                position: sqlite3_column_int64(stmt, 0), terms: .empty, strength: 0,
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

    private func wordSearchMarkRowIDs(
        table: WordTable,
        match: String,
        bit: UInt16,
        masks: inout RowTermMasks
    ) throws -> Int {
        var count = 0
        try wordSearchRows("SELECT rowid FROM \(table.fts) WHERE \(table.fts) MATCH ?", bindings: [.text(match)]) { stmt in
            count += 1
            masks.mark(sqlite3_column_int64(stmt, 0), bit: bit)
        }
        return count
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
