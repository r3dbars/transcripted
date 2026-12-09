import Foundation

// Candidate rows read by `TranscriptIndex.wordSearch` and the pure step that
// turns them into ranked items (see SearchScoring for the rules). Nothing here
// touches SQLite.

struct MeetingTurnCandidates {
    struct Turn {
        let position: Int64
        var terms: TermMask
        let strength: Double
        let speaker: String
        let start: Double
        let text: String

        init(position: Int64, terms: TermMask, strength: Double, speaker: String, start: Double, text: String) {
            self.position = position
            self.terms = terms
            self.strength = strength
            self.speaker = speaker
            self.start = start
            self.text = text
        }

        @_disfavoredOverload
        init(position: Int64, terms: Set<Int>, strength: Double, speaker: String, start: Double, text: String) {
            self.init(position: position, terms: TermMask(terms), strength: strength, speaker: speaker, start: start, text: text)
        }
    }

    let date: String
    let datetime: String
    var turns: [Turn]
}

struct SummaryCandidate {
    var terms: TermMask
    let strength: Double
    let title: String
    let attendees: String
    let decisions: String
    let actionItems: String
    let openQuestions: String
    let date: String
    let datetime: String

    init(
        terms: TermMask,
        strength: Double,
        title: String,
        attendees: String,
        decisions: String,
        actionItems: String,
        openQuestions: String,
        date: String,
        datetime: String
    ) {
        self.terms = terms
        self.strength = strength
        self.title = title
        self.attendees = attendees
        self.decisions = decisions
        self.actionItems = actionItems
        self.openQuestions = openQuestions
        self.date = date
        self.datetime = datetime
    }

    @_disfavoredOverload
    init(
        terms: Set<Int>,
        strength: Double,
        title: String,
        attendees: String,
        decisions: String,
        actionItems: String,
        openQuestions: String,
        date: String,
        datetime: String
    ) {
        self.init(
            terms: TermMask(terms), strength: strength, title: title, attendees: attendees,
            decisions: decisions, actionItems: actionItems, openQuestions: openQuestions,
            date: date, datetime: datetime
        )
    }
}

/// A meeting whose named speakers' labels hold query terms ("Priya" finds
/// the meetings Priya spoke in). Generic labels never get here.
struct SpeakerLabelMatch {
    let date: String
    let datetime: String
    var terms: TermMask
    var speakers: Set<String>
}

struct EntryCandidate {
    let kind: ContextKind
    let filename: String
    let entryId: String
    let title: String
    let date: String
    let datetime: String
    let snippet: ContextSearchSnippet
    var terms: TermMask
    let strength: Double
    var rowID: Int64 = 0
    var textLength: Int? = nil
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
    /// Named speakers whose label matched, when that is all that matched;
    /// their first turns become the snippets.
    let labelSpeakers: [String]
}

/// Turns candidate rows into ranked items. Pure: no SQLite.
struct WordScoringContext {
    typealias SummarySnippetBuilder = (_ words: [String], _ summary: SummaryCandidate, _ limit: Int) -> [SearchSnippet]

    let query: SearchQuery
    let profile: TermProfile
    let snippetsPerItem: Int

    private func words(_ terms: TermMask) -> [String] {
        terms.sorted().map { query.terms[$0].word }
    }

    func entryItem(_ candidate: EntryCandidate) -> RankedSearchItem? {
        guard profile.qualifies(candidate.terms) else { return nil }
        let share = profile.share(candidate.terms)
        let group = ContextSearchGroup(
            kind: candidate.kind, title: candidate.title, filename: candidate.filename, entryId: candidate.entryId,
            date: candidate.date, datetime: candidate.datetime, snippets: [candidate.snippet],
            score: SearchScoring.displayed(share), match: .words, matchedTerms: words(candidate.terms)
        )
        return RankedSearchItem(
            group: group,
            score: share,
            strength: candidate.strength,
            terms: candidate.terms,
            entryRowID: candidate.rowID == 0 ? nil : candidate.rowID,
            entryTextLength: candidate.textLength
        )
    }

    /// Scores every meeting by its best matching passage: the summary, a
    /// window of turns, or (when nothing else matched) a named speaker's
    /// label. Items come back without snippets; build them with
    /// `meetingSnippetRenderer` for the items that are returned.
    func meetingItems(
        turns: [String: MeetingTurnCandidates],
        summaries: [String: SummaryCandidate],
        labels: [String: SpeakerLabelMatch] = [:]
    ) -> (items: [RankedSearchItem], plans: [String: MeetingSnippetPlan]) {
        var items: [RankedSearchItem] = []
        var plans: [String: MeetingSnippetPlan] = [:]
        for filename in Set(turns.keys).union(summaries.keys).union(labels.keys) {
            let meeting = turns[filename]
            let summary = summaries[filename]
            let label = labels[filename]
            let speakerTerms = label?.terms ?? .empty
            let rawTurns = meeting?.turns ?? []
            var isSorted = true
            if rawTurns.count > 1 {
                for i in 1..<rawTurns.count where rawTurns[i].position < rawTurns[i - 1].position {
                    isSorted = false
                    break
                }
            }
            let sortedTurns = isSorted ? rawTurns : rawTurns.sorted { $0.position < $1.position }
            let transcript = SearchScoring.bestPassage(
                turns: sortedTurns.map { SearchScoring.Turn(position: $0.position, terms: $0.terms, strength: $0.strength) },
                profile: profile,
                extra: speakerTerms
            )
            // A summary that holds only common words cannot carry the
            // meeting, but a transcript passage still can.
            let summaryTerms = summary.map { $0.terms.union(speakerTerms) }
            let summaryShare = summaryTerms.flatMap { profile.qualifies($0) ? profile.share($0) : nil }
            // The summary leads when it scores at least as well: it is the
            // meeting's own short statement of what happened.
            let summaryLeads = summaryShare.map { $0 >= (transcript?.share ?? 0) } ?? false

            let share: Double
            let matched: TermMask
            var strength: Double
            if summaryLeads, let summary, let summaryShare, let summaryTerms {
                share = summaryShare
                matched = summaryTerms
                strength = summary.strength
            } else if let transcript {
                share = transcript.share
                matched = transcript.terms
                strength = transcript.strength
            } else if profile.qualifies(speakerTerms) {
                share = profile.share(speakerTerms)
                matched = speakerTerms
                strength = 0
            } else {
                continue
            }
            // Found in both the summary and the transcript: more evidence.
            if let transcript, let summary, let summaryShare, transcript.share == summaryShare {
                strength = transcript.strength + summary.strength
            }

            let title = summary.map { Self.summaryTitle($0.title, filename: filename) }
                ?? TranscriptLoader.fallbackMeetingTitle(forFilename: filename)
            let group = ContextSearchGroup(
                kind: .meeting, title: title, filename: filename, entryId: nil,
                date: meeting?.date ?? summary?.date ?? label?.date ?? "",
                datetime: meeting?.datetime ?? summary?.datetime ?? label?.datetime ?? "",
                snippets: [], score: SearchScoring.displayed(share), match: .words, matchedTerms: words(matched)
            )
            items.append(RankedSearchItem(group: group, score: share, strength: strength, terms: matched))
            plans[filename] = MeetingSnippetPlan(
                turns: sortedTurns,
                passagePositions: Set(transcript?.positions ?? []),
                summary: summary,
                summaryLeads: summaryLeads,
                labelSpeakers: sortedTurns.isEmpty && summary == nil ? (label?.speakers.sorted() ?? []) : []
            )
        }
        return (items, plans)
    }

    /// The best passage first (summary or transcript window, in time order),
    /// then the other matching turns, at most `snippetsPerItem`. A meeting
    /// matched only by a speaker's label shows that speaker's first turns.
    func meetingSnippetRenderer(
        _ plan: MeetingSnippetPlan,
        speakerTurns: [MeetingTurnCandidates.Turn],
        summarySnippets: @escaping SummarySnippetBuilder
    ) -> () -> [ContextSearchSnippet] {
        let limit = max(1, snippetsPerItem)
        let passage = Array(plan.turns.lazy.filter { plan.passagePositions.contains($0.position) }.prefix(limit))
        let slots = limit - passage.count
        var others: [MeetingTurnCandidates.Turn] = []
        if slots > 0 {
            // If the transcript leads and there is room after the summary,
            // all passage turns have already been used. Preserve duplicates
            // among the fillers, but skip duplicates of those passage turns.
            let used = Dictionary(grouping: plan.summaryLeads ? [] : passage, by: \.text)
            for turn in plan.turns where !plan.passagePositions.contains(turn.position) {
                if let sameText = used[turn.text],
                   sameText.contains(where: { Self.timestamp($0) == Self.timestamp(turn) }) { continue }
                if others.count == slots, let last = others.last, !Self.precedes(turn, last) { continue }
                let index = others.firstIndex { Self.precedes(turn, $0) } ?? others.endIndex
                others.insert(turn, at: index)
                if others.count > slots { others.removeLast() }
            }
        }

        // Keep only the bounded turn selection across vector ranking. Summary
        // field ordering and formatting can wait until this meeting is shown.
        return { [summary = plan.summary, summaryLeads = plan.summaryLeads, others] in
            let summaryList = summary.map { summarySnippets(query.terms.map(\.word), $0, limit) } ?? []
            let turns = passage + others
            var snippets: [SearchSnippet]
            if summaryLeads {
                snippets = Array(summaryList.prefix(turns.isEmpty ? limit : max(1, limit - 1)))
                snippets += turns.prefix(limit - snippets.count).map(Self.snippet)
            } else if turns.isEmpty && summary == nil {
                snippets = speakerTurns.prefix(limit).map(Self.snippet)
            } else {
                snippets = passage.prefix(summaryList.isEmpty ? limit : max(1, limit - 1)).map(Self.snippet)
                snippets += summaryList.prefix(min(1, limit - snippets.count))
                snippets += others.prefix(limit - snippets.count).map(Self.snippet)
            }
            return snippets.map {
                ContextSearchSnippet(text: $0.text, speaker: $0.speaker, speakerId: $0.speakerId, timestamp: $0.timestamp, sourceAppName: nil, delivery: nil)
            }
        }
    }

    private static func precedes(_ a: MeetingTurnCandidates.Turn, _ b: MeetingTurnCandidates.Turn) -> Bool {
        if a.terms.count != b.terms.count { return a.terms.count > b.terms.count }
        if a.strength != b.strength { return a.strength > b.strength }
        return a.position < b.position
    }

    private static func timestamp(_ turn: MeetingTurnCandidates.Turn) -> String {
        let seconds = Int(turn.start)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private static func snippet(_ turn: MeetingTurnCandidates.Turn) -> SearchSnippet {
        SearchSnippet(speaker: turn.speaker, speakerId: nil, timestamp: timestamp(turn), text: turn.text)
    }

    /// The indexed summary `title` column holds the title, then the prose
    /// summary on the next line.
    private static func summaryTitle(_ column: String, filename: String) -> String {
        let title = column.split(separator: "\n", maxSplits: 1).first.map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? TranscriptLoader.fallbackMeetingTitle(forFilename: filename) : title
    }
}
