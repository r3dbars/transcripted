import Foundation
import SQLite3
import TranscriptedCaptureKit

// Meeting read side: utterance search, speaker history, meeting lists, and
// person profiles. Split out of TranscriptIndex.swift; every query keeps its
// own queue.sync.

extension TranscriptIndex {
    // MARK: - Queries

    /// Meeting-only search, kept for callers that want meeting groups. Same
    /// engine and ranking as `searchContext` with `kind: .meeting`.
    func searchUtterances(query: String, speaker: String?, dateFrom: String?, dateTo: String?, maxMeetings: Int = 10, snippetsPerMeeting: Int = 3, mode: SearchMode = .lexical) throws -> GroupedSearchResult {
        let context = try searchContext(
            query: query, speaker: speaker, kind: .meeting, dateFrom: dateFrom, dateTo: dateTo,
            maxItems: maxMeetings, mode: mode, snippetsPerItem: snippetsPerMeeting
        )
        let groups = context.results.map { item in
            MeetingSearchGroup(
                meetingTitle: item.title,
                meetingDate: item.date,
                meetingDateTime: item.datetime,
                filename: item.filename,
                snippets: item.snippets.map {
                    SearchSnippet(speaker: $0.speaker ?? "", speakerId: $0.speakerId, timestamp: $0.timestamp ?? "", text: $0.text)
                },
                score: item.score
            )
        }
        return GroupedSearchResult(results: groups, totalMeetingsMatched: context.totalItemsMatched, truncated: context.truncated)
    }

    /// Summary snippets for a meeting whose summary document matched: fields
    /// holding a query word first, then the rest, at most `limit`.
    static func summarySearchSnippets(words: [String], summary: SummaryCandidate, limit: Int) -> [SearchSnippet] {
        summarySearchSnippets(
            queryTokens: words,
            title: summary.title,
            attendees: summary.attendees,
            decisions: summary.decisions,
            actionItems: summary.actionItems,
            openQuestions: summary.openQuestions,
            limit: limit
        )
    }

    private static func summaryTitleAndProse(_ column: String) -> (title: String, summary: String) {
        let parts = column.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let title = parts.first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let summary = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines) : ""
        return (title, summary)
    }

    private static func summarySearchSnippets(
        queryTokens: [String],
        title: String,
        attendees: String,
        decisions: String,
        actionItems: String,
        openQuestions: String,
        limit: Int
    ) -> [SearchSnippet] {
        let titleAndProse = summaryTitleAndProse(title)
        let fields: [(label: String, text: String)] = [
            ("Title", titleAndProse.title),
            ("Summary", titleAndProse.summary),
            ("Decisions", decisions),
            ("Action Items", actionItems),
            ("Open Questions", openQuestions),
            ("Attendees", attendees)
        ]

        let orderedFields = fields.sorted { lhs, rhs in
            let lhsMatches = summaryField(lhs.text, matchesAny: queryTokens)
            let rhsMatches = summaryField(rhs.text, matchesAny: queryTokens)
            return lhsMatches == rhsMatches ? false : lhsMatches
        }

        let snippets = orderedFields.compactMap { field -> SearchSnippet? in
            let trimmed = field.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return SearchSnippet(
                speaker: "Summary",
                speakerId: nil,
                timestamp: field.label,
                text: "\(field.label): \(singleLineSummarySnippet(trimmed))"
            )
        }
        return Array(snippets.prefix(max(1, limit)))
    }

    private static func summaryField(_ text: String, matchesAny queryTokens: [String]) -> Bool {
        guard !queryTokens.isEmpty else { return false }
        let normalized = text.lowercased()
        return queryTokens.contains { normalized.contains($0) }
    }

    private static func singleLineSummarySnippet(_ text: String) -> String {
        let singleLine = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " | ")
        return String(singleLine.prefix(320))
    }

    func getSpeakerHistory(speaker: String) throws -> SpeakerHistoryResult {
        try speakerHistoryMatches(speaker: speaker).history
    }

    private func speakerHistoryMatches(
        speaker: String
    ) throws -> (history: SpeakerHistoryResult, matchedNamesByMeeting: [String: Set<String>]) {
        return try queue.sync {
            var matchCondition: String
            var matchBindings: [SQLBinding]

            if UUID(uuidString: speaker) != nil {
                matchCondition = "ms.persistent_speaker_id = ?"
                matchBindings = [.text(speaker)]
            } else {
                let names = NameVariants.expandName(speaker)
                let exactConditions = names.map { _ in "ms.speaker_name COLLATE NOCASE = ?" }
                let likeConditions = names.map { _ in "ms.speaker_name COLLATE NOCASE LIKE ?" }
                matchCondition = "(" + (exactConditions + likeConditions).joined(separator: " OR ") + ")"
                matchBindings = names.map { .text($0) } + names.map { .text("%\($0)%") }
            }

            let sql = """
                SELECT ms.filename, ms.speaker_name, ms.persistent_speaker_id,
                       ms.word_count, ms.speaking_seconds,
                       m.date, m.duration_seconds, m.speaker_count,
                       (SELECT text FROM utterances u
                        WHERE u.filename = ms.filename AND u.speaker_name = ms.speaker_name
                        ORDER BY u.utterance_start LIMIT 1) AS preview_snippet
                FROM meeting_speakers ms
                JOIN meetings m ON m.filename = ms.filename
                WHERE \(matchCondition)
                ORDER BY m.date DESC
            """

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw MCPIndexError.queryFailed(dbError())
            }
            defer { sqlite3_finalize(stmt) }

            for (i, binding) in matchBindings.enumerated() {
                bind(stmt: stmt, index: Int32(i + 1), value: binding)
            }

            var meetings: [SpeakerMeeting] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let filename = colText(stmt, 0)
                let speakerName = colText(stmt, 1)

                meetings.append(SpeakerMeeting(
                    filename: filename,
                    speakerName: speakerName,
                    persistentSpeakerId: colTextOptional(stmt, 2),
                    wordCount: Int(sqlite3_column_int64(stmt, 3)),
                    speakingSeconds: sqlite3_column_double(stmt, 4),
                    meetingDate: colText(stmt, 5),
                    meetingDurationSeconds: Int(sqlite3_column_int64(stmt, 6)),
                    meetingSpeakerCount: Int(sqlite3_column_int64(stmt, 7)),
                    previewSnippet: String(colText(stmt, 8).prefix(150))
                ))
            }

            // Keep the existing first matched row as each meeting's representative.
            // Multiple matched names contribute metrics, not extra meetings.
            var grouped: [String: [SpeakerMeeting]] = [:]
            var filenameOrder: [String] = []
            for meeting in meetings {
                if grouped[meeting.filename] == nil { filenameOrder.append(meeting.filename) }
                grouped[meeting.filename, default: []].append(meeting)
            }
            let uniqueMeetings = filenameOrder.compactMap { filename -> SpeakerMeeting? in
                guard let rows = grouped[filename], let first = rows.first else { return nil }
                return SpeakerMeeting(
                    filename: first.filename,
                    speakerName: first.speakerName,
                    persistentSpeakerId: first.persistentSpeakerId,
                    wordCount: rows.reduce(0) { $0 + $1.wordCount },
                    speakingSeconds: rows.reduce(0.0) { $0 + $1.speakingSeconds },
                    meetingDate: first.meetingDate,
                    meetingDurationSeconds: first.meetingDurationSeconds,
                    meetingSpeakerCount: first.meetingSpeakerCount,
                    previewSnippet: first.previewSnippet
                )
            }
            let history = SpeakerHistoryResult(
                queriedName: speaker,
                matchedName: meetings.first?.speakerName ?? speaker,
                persistentSpeakerId: meetings.compactMap(\.persistentSpeakerId).first,
                meetingCount: uniqueMeetings.count,
                totalWordCount: meetings.reduce(0) { $0 + $1.wordCount },
                totalSpeakingSeconds: meetings.reduce(0.0) { $0 + $1.speakingSeconds },
                meetings: uniqueMeetings
            )
            return (history, grouped.mapValues { Set($0.map(\.speakerName)) })
        }
    }

    // MARK: - List Meetings (with date filter)

    /// Internal, not `private`, only so listRecentContext in
    /// TranscriptIndex+Context.swift can reach it. Nothing outside this type
    /// should touch it.
    struct MeetingQueryRow {
        var summary: MeetingSummary
        let firstUtterance: String
    }

    /// Internal, not `private`, only so listRecentContext in
    /// TranscriptIndex+Context.swift can reach it. Nothing outside this type
    /// should touch it.
    func queryMeetings(
        count: Int,
        dateFrom: String?,
        dateTo: String?,
        includeFirstUtterance: Bool
    ) throws -> [MeetingQueryRow] {
        return try queue.sync {
            let limit = max(1, min(count, 50))

            var sql = """
                SELECT m.filename, m.date, m.datetime, m.duration_seconds, m.speaker_count, m.word_count
            """
            if includeFirstUtterance {
                sql += ", (SELECT text FROM utterances u WHERE u.filename = m.filename ORDER BY u.utterance_start LIMIT 1) AS first_utterance"
            }
            sql += " FROM meetings m"

            var bindings: [SQLBinding] = []
            var conditions: [String] = []

            if let dateFrom = dateFrom {
                conditions.append("m.date >= ?")
                bindings.append(.text(dateFrom))
            }
            if let dateTo = dateTo {
                conditions.append("m.date <= ?")
                bindings.append(.text(dateTo))
            }

            if !conditions.isEmpty {
                sql += " WHERE " + conditions.joined(separator: " AND ")
            }
            sql += " ORDER BY m.datetime DESC LIMIT ?"
            bindings.append(.int(limit))

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw MCPIndexError.queryFailed(dbError())
            }
            defer { sqlite3_finalize(stmt) }

            for (i, binding) in bindings.enumerated() {
                bind(stmt: stmt, index: Int32(i + 1), value: binding)
            }

            var meetings: [MeetingQueryRow] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                meetings.append(MeetingQueryRow(
                    summary: MeetingSummary(
                        filename: colText(stmt, 0),
                        date: colText(stmt, 1),
                        datetime: colText(stmt, 2),
                        durationSeconds: Int(sqlite3_column_int64(stmt, 3)),
                        speakerCount: Int(sqlite3_column_int64(stmt, 4)),
                        wordCount: Int(sqlite3_column_int64(stmt, 5)),
                        speakers: []
                    ),
                    firstUtterance: includeFirstUtterance ? colText(stmt, 6) : ""
                ))
            }

            // Batch-fetch speakers for all returned meetings
            if !meetings.isEmpty {
                let filenames = meetings.map { $0.summary.filename }
                let placeholders = filenames.map { _ in "?" }.joined(separator: ", ")
                let speakerSql = "SELECT filename, speaker_name, persistent_speaker_id, word_count, speaking_seconds FROM meeting_speakers WHERE filename IN (\(placeholders))"

                var spStmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, speakerSql, -1, &spStmt, nil) == SQLITE_OK else {
                    return meetings
                }
                defer { sqlite3_finalize(spStmt) }

                for (i, f) in filenames.enumerated() {
                    sqlite3_bind_text(spStmt, Int32(i + 1), (f as NSString).utf8String, -1, SQLITE_TRANSIENT)
                }

                var speakersByMeeting: [String: [MeetingSpeaker]] = [:]
                while sqlite3_step(spStmt) == SQLITE_ROW {
                    let filename = colText(spStmt, 0)
                    speakersByMeeting[filename, default: []].append(MeetingSpeaker(
                        name: colText(spStmt, 1),
                        persistentSpeakerId: colTextOptional(spStmt, 2),
                        wordCount: Int(sqlite3_column_int64(spStmt, 3)),
                        speakingSeconds: sqlite3_column_double(spStmt, 4)
                    ))
                }

                for i in meetings.indices {
                    meetings[i].summary.speakers = speakersByMeeting[meetings[i].summary.filename] ?? []
                }
            }

            return meetings
        }
    }

    func listMeetings(count: Int, dateFrom: String? = nil, dateTo: String? = nil) throws -> [MeetingSummary] {
        try queryMeetings(
            count: count,
            dateFrom: dateFrom,
            dateTo: dateTo,
            includeFirstUtterance: false
        ).map(\.summary)
    }

    // MARK: - Person Profile (who_is)

    func getPersonProfile(speaker: String) throws -> PersonProfile {
        let matches = try speakerHistoryMatches(speaker: speaker)
        let history = matches.history

        // Batch-fetch all co-speakers for all meetings in one query
        let allFilenames = history.meetings.map(\.filename)
        var coSpeakersByMeeting: [String: [String]] = [:]

        if !allFilenames.isEmpty {
            queue.sync {
                let placeholders = allFilenames.map { _ in "?" }.joined(separator: ", ")
                let sql = "SELECT filename, speaker_name FROM meeting_speakers WHERE filename IN (\(placeholders)) AND speaker_name NOT LIKE 'Speaker %'"
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
                defer { sqlite3_finalize(stmt) }
                for (i, f) in allFilenames.enumerated() {
                    sqlite3_bind_text(stmt, Int32(i + 1), (f as NSString).utf8String, -1, SQLITE_TRANSIENT)
                }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let filename = colText(stmt, 0)
                    let name = colText(stmt, 1)
                    // (filename, speaker_name) is the stored row's primary key.
                    // An alias from another meeting can belong to someone else.
                    guard matches.matchedNamesByMeeting[filename]?.contains(name) != true else { continue }
                    coSpeakersByMeeting[filename, default: []].append(name)
                }
            }
        }

        // Tally co-speaker frequency across all meetings
        var coSpeakerCounts: [String: Int] = [:]
        for meeting in history.meetings {
            for name in coSpeakersByMeeting[meeting.filename] ?? [] {
                coSpeakerCounts[name, default: 0] += 1
            }
        }

        let topCoSpeakers = coSpeakerCounts.sorted { $0.value > $1.value }.prefix(5).map(\.key)

        let quotes = history.meetings.prefix(5).compactMap { $0.previewSnippet.isEmpty ? nil : $0.previewSnippet }

        let recentMeetings = history.meetings.prefix(10).map { meeting in
            PersonMeetingEntry(
                filename: meeting.filename,
                date: meeting.meetingDate,
                wordCount: meeting.wordCount,
                speakingMinutes: meeting.speakingSeconds / 60.0,
                otherSpeakers: coSpeakersByMeeting[meeting.filename] ?? []
            )
        }

        return PersonProfile(
            name: history.matchedName,
            persistentSpeakerId: history.persistentSpeakerId,
            meetingCount: history.meetingCount,
            totalWordCount: history.totalWordCount,
            totalSpeakingMinutes: history.totalSpeakingSeconds / 60.0,
            firstSeen: history.meetings.last?.meetingDate ?? "",
            lastSeen: history.meetings.first?.meetingDate ?? "",
            frequentCoSpeakers: Array(topCoSpeakers),
            recentMeetings: Array(recentMeetings),
            representativeQuotes: Array(quotes)
        )
    }
}
