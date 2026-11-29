import Foundation

/// Every passage of the meaning index in memory, with the vectors of one
/// embedder identity packed into one matrix for scanning.
struct MeaningSnapshot {
    let generation: Int64
    let identityKey: String
    let dimensions: Int
    /// True once a pass has built passages for every file.
    let synced: Bool
    let ids: [Int64]
    let passages: [MeaningPassage]
    /// Row of each passage's vector in `matrix`, or -1 when it has none yet.
    let vectorRow: [Int]
    let matrix: [Float]
    let vectorCount: Int
    let positionByID: [Int64: Int]
    /// Per passage, worked out once per load: its item key and its
    /// short-passage penalty.
    let keys: [String]
    let penalties: [Double]

    var passageCount: Int { passages.count }
    var isComplete: Bool { synced && vectorCount == passages.count }

    struct Builder {
        let generation: Int64
        let identityKey: String
        let dimensions: Int
        var synced = false
        private var ids: [Int64] = []
        private var passages: [MeaningPassage] = []
        private var vectorRow: [Int] = []
        private var matrix: [Float] = []
        private var vectorCount = 0

        init(generation: Int64, identityKey: String, dimensions: Int) {
            self.generation = generation
            self.identityKey = identityKey
            self.dimensions = dimensions
        }

        /// A vector of the wrong size counts as missing.
        mutating func append(id: Int64, passage: MeaningPassage, vector: [Float]?) {
            ids.append(id)
            passages.append(passage)
            if let vector, vector.count == dimensions, dimensions > 0 {
                vectorRow.append(vectorCount)
                matrix.append(contentsOf: vector)
                vectorCount += 1
            } else {
                vectorRow.append(-1)
            }
        }

        func build() -> MeaningSnapshot {
            var positions: [Int64: Int] = [:]
            positions.reserveCapacity(ids.count)
            for (position, id) in ids.enumerated() { positions[id] = position }
            return MeaningSnapshot(
                generation: generation, identityKey: identityKey, dimensions: dimensions, synced: synced,
                ids: ids, passages: passages, vectorRow: vectorRow, matrix: matrix, vectorCount: vectorCount,
                positionByID: positions,
                keys: passages.map(MeaningRanking.itemKey),
                penalties: passages.map { MeaningPassageRules.shortPenalty(characters: $0.characterCount) }
            )
        }
    }
}

/// Ranks captures by meaning. Pure: the caller supplies the snapshot, the
/// query vector, which query terms each passage holds, and the word matches.
///
/// - A passage with a vector scores `similarity + coverageWeight x coverage`,
///   where similarity is cosine minus the short-passage penalty and coverage
///   is the share of the query's content words the passage holds (unweighted).
/// - A capture scores its best passage. Kinds share one list.
/// - A capture that matched by words but has no vector in scope (indexing
///   is partial, or every passage is under the vector length floor) competes
///   on its word score mapped onto the same scale, so it is never lost.
/// - A capture with no word match must reach `floor` similarity to be shown,
///   or `noWordFloor` when nothing in scope matched any query word.
/// - `semantic` mode ranks by similarity alone and has no word-only items.
enum MeaningRanking {
    static let coverageWeight = 0.10
    /// `match_quality` is `strong` by meaning when the top result is at least
    /// this similar and leads the next by `strongLead`: on the evaluation
    /// question sets the right capture was first in about nine of ten such
    /// replies.
    static let strongSimilarity = 0.78
    static let strongLead = 0.03
    /// Under this, with fewer than two query words in the top passage, the
    /// evidence is thin and the reply says so.
    static let thinSimilarity = 0.70
    /// A capture found only by meaning needs this similarity to be counted.
    static let floor = 0.60
    /// When no capture in scope holds any query word, a meaning match needs
    /// this much, or the reply is `none`. Above what nonsense queries reach.
    static let noWordFloor = 0.80
    /// Word-only captures: `wordOnlyBase + wordOnlyShareWeight x word score
    /// + coverageWeight x coverage - short penalty`.
    static let wordOnlyBase = 0.55
    static let wordOnlyShareWeight = 0.25

    enum Mode {
        case hybrid
        case semantic
    }

    struct Scope {
        let kind: ContextKind
        let speaker: String?
        let dateFrom: String?
        let dateTo: String?
    }

    struct Outcome {
        /// The best `maxItems` captures, in order.
        let items: [RankedSearchItem]
        /// Every capture worth showing (the pool `items` is cut from).
        let poolCount: Int
        /// Best passage similarity of the top item, when it has a vector.
        let topSimilarity: Double?
        /// How far the top item's score leads the next one's (nil alone).
        let topLead: Double?
        /// Query terms in the top item's best passage or its word match.
        let topTerms: Set<Int>
        /// Passages in scope that have a vector. Zero means the meaning
        /// index could not rank anything here.
        let vectorsInScope: Int
    }

    private struct Candidate {
        let key: String
        let score: Double
        let strength: Double
        let datetime: String
        /// Best passage, nil for a word-only item.
        let position: Int?
        let similarity: Double?
        let terms: Set<Int>
        let word: RankedSearchItem?
    }

    /// Captures in scope, best first. `coverage` maps passage ids to the
    /// indexes of the query terms each holds; `words` are the word matches
    /// for the same scope (merged in hybrid; in semantic they only tell
    /// whether any query word was found).
    static func rank(
        snapshot: MeaningSnapshot,
        query: [Float],
        coverage: [Int64: Set<Int>],
        termCount: Int,
        scope: Scope,
        words: WordSearchOutcome,
        mode: Mode,
        maxItems: Int,
        snippetsPerItem: Int,
        queryWords: [String],
        timeZone: TimeZone = .current
    ) -> Outcome {
        let dots = VectorMath.dots(matrix: snapshot.matrix, rows: snapshot.vectorCount, dimensions: snapshot.dimensions, query: query)
        let speakerNames = scope.speaker.map { NameVariants.expandName($0).map { $0.lowercased() } }

        var best: [String: (position: Int, similarity: Double, score: Double, terms: Set<Int>)] = [:]
        var vectorsInScope = 0
        for position in snapshot.passages.indices {
            let row = snapshot.vectorRow[position]
            guard row >= 0, row < dots.count else { continue }
            let passage = snapshot.passages[position]
            guard inScope(passage, scope: scope, speakerNames: speakerNames) else { continue }
            vectorsInScope += 1
            let similarity = Double(dots[row]) - snapshot.penalties[position]
            let terms = coverage[snapshot.ids[position]] ?? []
            let share = termCount > 0 ? Double(terms.count) / Double(termCount) : 0
            let score = mode == .semantic ? similarity : similarity + coverageWeight * share
            let key = snapshot.keys[position]
            if let current = best[key], current.score >= score { continue }
            best[key] = (position, similarity, score, terms)
        }

        let wordItems = mode == .hybrid ? words.items : []
        var wordByKey: [String: RankedSearchItem] = [:]
        for item in wordItems { wordByKey[item.key] = item }
        let meaningFloor = words.items.isEmpty ? noWordFloor : floor

        var candidates: [Candidate] = []
        for (key, hit) in best {
            let word = wordByKey[key]
            guard word != nil || hit.similarity >= meaningFloor else { continue }
            candidates.append(Candidate(
                key: key, score: hit.score, strength: word?.strength ?? 0,
                datetime: snapshot.passages[hit.position].datetime, position: hit.position,
                similarity: hit.similarity, terms: hit.terms.union(word?.terms ?? []), word: word
            ))
        }
        // Word matches with no vector in scope keep their place on the word
        // score.
        for word in wordItems where best[word.key] == nil {
            let coverageShare = termCount > 0 ? Double(word.terms.count) / Double(termCount) : 0
            let length = word.group.kind == .meeting ? MeaningPassageRules.shortCharacters : (word.group.snippets.first?.text.count ?? 0)
            let score = wordOnlyBase + wordOnlyShareWeight * word.score + coverageWeight * coverageShare
                - MeaningPassageRules.shortPenalty(characters: length)
            candidates.append(Candidate(
                key: word.key, score: score, strength: word.strength, datetime: word.group.datetime,
                position: nil, similarity: nil, terms: word.terms, word: word
            ))
        }

        let ordered = sorted(candidates, timeZone: timeZone)
        let items = ordered.prefix(max(1, maxItems)).map { candidate -> RankedSearchItem in
            materialize(
                candidate, snapshot: snapshot, mode: mode, speakerNames: speakerNames,
                queryWords: queryWords, snippetsPerItem: snippetsPerItem
            )
        }
        let top = ordered.first
        return Outcome(
            items: items,
            poolCount: ordered.count,
            topSimilarity: top?.similarity,
            topLead: ordered.count > 1 ? ordered[0].score - ordered[1].score : nil,
            topTerms: top?.terms ?? [],
            vectorsInScope: vectorsInScope
        )
    }

    /// Score, then word strength, then newer first, then the key, as
    /// `SearchOrdering` orders word matches. Times are read only for ties.
    private static func sorted(_ candidates: [Candidate], timeZone: TimeZone) -> [Candidate] {
        let parser = RecentContextInstantParser(timeZone: timeZone)
        var instants: [String: Date] = [:]
        func instant(_ datetime: String) -> Date {
            if let known = instants[datetime] { return known }
            let parsed = parser.date(from: datetime) ?? .distantPast
            instants[datetime] = parsed
            return parsed
        }
        return candidates.sorted { a, b in
            if a.score != b.score { return a.score > b.score }
            if a.strength != b.strength { return a.strength > b.strength }
            let first = instant(a.datetime), second = instant(b.datetime)
            if first != second { return first > second }
            return a.key < b.key
        }
    }

    private static func materialize(
        _ candidate: Candidate,
        snapshot: MeaningSnapshot,
        mode: Mode,
        speakerNames: [String]?,
        queryWords: [String],
        snippetsPerItem: Int
    ) -> RankedSearchItem {
        guard let position = candidate.position else {
            // Word-only: the word match as it is, on the shared scale.
            var group = candidate.word?.group ?? ContextSearchGroup(
                kind: .meeting, title: "", filename: "", entryId: nil, date: "", datetime: "", snippets: []
            )
            group.score = SearchScoring.displayed(candidate.score)
            return RankedSearchItem(group: group, score: candidate.score, strength: candidate.strength, terms: candidate.terms)
        }
        let word = candidate.word
        var group = meaningGroup(
            passage: snapshot.passages[position], speakerNames: speakerNames, queryWords: queryWords,
            snippetsPerItem: snippetsPerItem, wordSnippets: word?.group.snippets ?? []
        )
        group.score = SearchScoring.displayed(candidate.score)
        group.similarity = candidate.similarity.map(SearchScoring.displayed)
        if let word {
            group.match = .words
            group.matchedTerms = word.group.matchedTerms
        } else {
            group.match = .meaning
            let found = candidate.terms.sorted().compactMap { $0 < queryWords.count ? queryWords[$0] : nil }
            group.matchedTerms = found.isEmpty ? nil : found
        }
        return RankedSearchItem(group: group, score: candidate.score, strength: candidate.strength, terms: candidate.terms)
    }

    /// Same key as `RankedSearchItem.key`: a meeting is one item, each
    /// dictation or writing entry is one item.
    static func itemKey(_ passage: MeaningPassage) -> String {
        "\(passage.kind.rawValue)\u{1}\(passage.filename)\u{1}\(passage.entryId ?? "")"
    }

    /// Kind, dates, and for a speaker filter, a meeting window holding a
    /// turn by that person (summaries hold no one's words).
    static func inScope(_ passage: MeaningPassage, scope: Scope, speakerNames: [String]?) -> Bool {
        guard scope.kind.includes(passage.kind) else { return false }
        if let from = scope.dateFrom, passage.date < from { return false }
        if let to = scope.dateTo, passage.date > to { return false }
        if let speakerNames {
            guard passage.kind == .meeting, !passage.isSummary else { return false }
            return passage.turns.contains { speakerMatches($0.speaker, names: speakerNames) }
        }
        return true
    }

    /// The word search's rule: the name or a variant, exactly or inside the
    /// label ("Jenny" finds "Jenny Wen"), ignoring case.
    static func speakerMatches(_ label: String, names: [String]) -> Bool {
        let lower = label.lowercased()
        return names.contains { lower == $0 || lower.contains($0) }
    }

    private static func meaningGroup(
        passage: MeaningPassage,
        speakerNames: [String]?,
        queryWords: [String],
        snippetsPerItem: Int,
        wordSnippets: [ContextSearchSnippet]
    ) -> ContextSearchGroup {
        let limit = max(1, snippetsPerItem)
        var snippets: [ContextSearchSnippet]
        switch passage.kind {
        case .meeting where passage.isSummary:
            snippets = [ContextSearchSnippet(
                text: "Summary: \(passage.text)", speaker: "Summary", speakerId: nil, timestamp: "Summary",
                sourceAppName: nil, delivery: nil
            )]
        case .meeting:
            let turns = speakerNames.map { names in passage.turns.filter { speakerMatches($0.speaker, names: names) } } ?? passage.turns
            snippets = pickTurns(turns, limit: limit, queryWords: queryWords).map {
                let seconds = Int($0.start)
                return ContextSearchSnippet(
                    text: $0.text, speaker: $0.speaker, speakerId: nil,
                    timestamp: String(format: "%d:%02d", seconds / 60, seconds % 60), sourceAppName: nil, delivery: nil
                )
            }
        default:
            snippets = [ContextSearchSnippet(
                text: passage.text, speaker: nil, speakerId: nil, timestamp: nil,
                sourceAppName: passage.sourceAppName, delivery: passage.delivery
            )]
        }
        // A meeting passage found by meaning alone, in an item that also
        // matched words elsewhere: show where the words are too.
        if passage.kind == .meeting, snippets.count < limit, !wordSnippets.isEmpty {
            let shown = Set(snippets.map { "\($0.timestamp ?? "")\u{1}\($0.text)" })
            snippets += wordSnippets.filter { !shown.contains("\($0.timestamp ?? "")\u{1}\($0.text)") }.prefix(limit - snippets.count)
        }
        return ContextSearchGroup(
            kind: passage.kind,
            title: passage.kind == .meeting ? TranscriptLoader.fallbackMeetingTitle(forFilename: passage.filename) : (passage.label ?? ""),
            filename: passage.filename,
            entryId: passage.entryId,
            date: passage.date,
            datetime: passage.datetime,
            snippets: snippets
        )
    }

    /// Up to `limit` turns of a window, in time order: the ones holding the
    /// most query words first, then the longest.
    static func pickTurns(_ turns: [MeaningPassage.Turn], limit: Int, queryWords: [String]) -> [MeaningPassage.Turn] {
        guard turns.count > limit else { return turns }
        let lowered = queryWords.map { $0.lowercased() }
        let ranked = turns.indices.sorted { a, b in
            let hitsA = lowered.filter { turns[a].text.lowercased().contains($0) }.count
            let hitsB = lowered.filter { turns[b].text.lowercased().contains($0) }.count
            if hitsA != hitsB { return hitsA > hitsB }
            if turns[a].text.count != turns[b].text.count { return turns[a].text.count > turns[b].text.count }
            return a < b
        }
        return ranked.prefix(limit).sorted().map { turns[$0] }
    }
}
