import Foundation

/// Ranks captures by meaning. Pure: the caller supplies the snapshot, the
/// query vector, which query terms each passage holds, the word matches, and
/// the word index's current file stamps.
///
/// - A passage with a vector scores `similarity + coverageWeight x coverage`,
///   where similarity is cosine minus the short-passage penalty and coverage
///   is the share of the query's content words the passage holds (unweighted).
/// - A capture scores its best passage. Kinds share one list.
/// - A passage cut from a file the word index no longer has, or from an
///   older version of it, is never used: until it is cut again its capture
///   is found by its words only.
/// - A speaker filter uses only meeting windows where at least
///   `speakerShare` of the words are that person's, so a result is ranked on
///   their own words, never on what others said to them. Their other turns
///   are found by words.
/// - A capture that matched by words but has no usable vector in scope
///   (indexing is partial, the passage is stale, or under the length floor)
///   competes on its word score mapped onto the same scale, so it is never
///   lost.
/// - A capture with no word match must reach `floor` similarity to be shown
///   or counted, or `noWordFloor` when nothing in scope matched any query
///   word.
/// - `semantic` mode ranks by similarity alone and has no word-only items.
enum MeaningRanking {
    static let coverageWeight = 0.10
    /// `match_quality` is `strong` by meaning when the top result is at least
    /// this similar, leads the next by `strongLead`, and its passage holds
    /// enough of the query (the word rule's "two terms, or the only one").
    static let strongSimilarity = 0.78
    static let strongLead = 0.03
    /// Under this, with fewer than two query words in the top passage, the
    /// evidence is thin and the reply says so.
    static let thinSimilarity = 0.70
    /// A capture found only by meaning needs this similarity to be shown or
    /// counted in `total_items_matched`. On the evaluation sets every right
    /// answer found by meaning alone sat at 0.71 or above, and the four
    /// questions with no answer in the library topped out at 0.63 to 0.70;
    /// unrelated text sits from about 0.6 up, so a lower floor counts most
    /// of the library.
    static let floor = 0.70
    /// When no capture in scope holds any query word, a meaning match needs
    /// this much, or the reply is `none`. Above what nonsense queries reach.
    static let noWordFloor = 0.80
    /// Word-only captures: `wordOnlyBase + wordOnlyShareWeight x word score
    /// + coverageWeight x coverage - short penalty`.
    static let wordOnlyBase = 0.55
    /// With a speaker filter, the share of a window's words that must be
    /// that person's for its vector to stand for what they said. A short
    /// "okay, go ahead" from someone else does not disqualify a long turn;
    /// a real exchange does.
    static let speakerShare = 0.9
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
        var enabledKinds: Set<ContextKind> = [.meeting, .dictation, .writing]
    }

    struct Candidate {
        let key: String
        let score: Double
        let strength: Double
        let datetime: String
        /// Best passage's position in the snapshot; nil for a word-only item.
        let position: Int?
        let similarity: Double?
        let terms: TermMask
        let word: RankedSearchItem?
    }

    struct Outcome {
        /// Every capture worth showing, best first.
        let ordered: [Candidate]
        /// Best passage similarity of the top item, when it has a vector.
        let topSimilarity: Double?
        /// How far the top item's score leads the next one's (nil alone).
        let topLead: Double?
        /// Query terms in the top item's best passage or its word match.
        let topTerms: TermMask
        /// Usable passages in scope that have a vector. Zero means the
        /// meaning index could not rank anything here.
        let vectorsInScope: Int

        var poolCount: Int { ordered.count }
    }

    /// Compatibility overload accepting dictionary coverage (`[Int64: Set<Int>]`).
    static func rank(
        snapshot: MeaningSnapshot,
        query: [Float],
        coverage: [Int64: Set<Int>],
        termCount: Int,
        scope: Scope,
        words: WordSearchOutcome,
        mode: Mode,
        liveStamps: [String: Double]?,
        timeZone: TimeZone = .current
    ) -> Outcome {
        var flat = [UInt16](repeating: 0, count: snapshot.passageCount)
        for (id, termSet) in coverage {
            if let pos = snapshot.positionByID[id] {
                flat[Int(pos)] = TermMask(termSet).bits
            }
        }
        return rank(
            snapshot: snapshot, query: query, coverage: flat, termCount: termCount,
            scope: scope, words: words, mode: mode, liveStamps: liveStamps, timeZone: timeZone
        )
    }

    /// Captures in scope, best first. `coverage` is a flat `UInt16` term-bitmask
    /// array indexed by snapshot position (`0..<snapshot.passageCount`); `words`
    /// are the word matches for the same scope (merged in hybrid; in semantic
    /// they only tell whether any query word was found). `liveStamps` is the
    /// word index's stamp per file; nil skips the staleness check.
    static func rank(
        snapshot: MeaningSnapshot,
        query: [Float],
        coverage: [UInt16],
        termCount: Int,
        scope: Scope,
        words: WordSearchOutcome,
        mode: Mode,
        liveStamps: [String: Double]?,
        timeZone: TimeZone = .current
    ) -> Outcome {
        let dots = snapshot.dots(query)
        let speakerNames = scope.speaker.map(names(for:))
        let labelMatches = speakerNames.map { names in snapshot.speakerLabels.map { speakerMatches($0, names: names) } }
        let fileLive: [Bool] = snapshot.files.indices.map { file in
            guard let liveStamps else { return true }
            guard let live = liveStamps[snapshot.files[file]] else { return false }
            return abs(live - snapshot.fileStamps[file]) < 0.0005
        }
        let itemInScope: [Bool] = snapshot.items.map { item in
            guard scope.kind.includes(item.kind), scope.enabledKinds.contains(item.kind), fileLive[Int(item.file)] else { return false }
            if let from = scope.dateFrom, item.date < from { return false }
            if let to = scope.dateTo, item.date > to { return false }
            return speakerNames == nil || item.kind == .meeting
        }

        struct BestHit {
            var position: Int
            var similarity: Double
            var score: Double
            var terms: TermMask
        }
        var best = [BestHit?](repeating: nil, count: snapshot.items.count)
        var vectorsInScope = 0
        let invTermCount = termCount > 0 ? 1.0 / Double(termCount) : 0.0
        let coverageCount = coverage.count
        let dotsCount = dots.count
        for position in 0..<snapshot.passageCount {
            let row = Int(snapshot.vectorRow[position])
            guard row >= 0, row < dotsCount else { continue }
            let itemIndex = Int(snapshot.itemOf[position])
            guard itemInScope[itemIndex] else { continue }
            if let labelMatches {
                // Their own words: a window that is (nearly) all theirs.
                let words = snapshot.speakers[position]
                let total = words.reduce(0) { $0 + Int($1.words) }
                let own = words.reduce(0) { labelMatches[Int($1.label)] ? $0 + Int($1.words) : $0 }
                guard !snapshot.isSummary[position], own > 0, Double(own) >= speakerShare * Double(total) else { continue }
            }
            vectorsInScope += 1
            let similarity = Double(dots[row]) - snapshot.penalties[position]
            let terms = TermMask(bits: position < coverageCount ? coverage[position] : 0)
            let share = Double(terms.count) * invTermCount
            let score = mode == .semantic ? similarity : similarity + coverageWeight * share
            if let current = best[itemIndex], current.score >= score { continue }
            best[itemIndex] = BestHit(position: position, similarity: similarity, score: score, terms: terms)
        }

        let wordItems = mode == .hybrid ? words.items : []
        var wordByKey: [String: RankedSearchItem] = [:]
        wordByKey.reserveCapacity(wordItems.count)
        for item in wordItems { wordByKey[item.key] = item }
        let meaningFloor = words.items.isEmpty ? noWordFloor : floor

        var candidates: [Candidate] = []
        var ranked: Set<String> = []
        for itemIndex in best.indices {
            guard let hit = best[itemIndex] else { continue }
            let snapItem = snapshot.items[itemIndex]
            let key = snapItem.key
            let word = wordByKey[key]
            guard word != nil || hit.similarity >= meaningFloor else { continue }
            ranked.insert(key)
            candidates.append(Candidate(
                key: key, score: hit.score, strength: word?.strength ?? 0,
                datetime: snapItem.datetime, position: hit.position,
                similarity: hit.similarity, terms: hit.terms.union(word?.terms ?? .empty), word: word
            ))
        }
        // Word matches with no usable vector in scope keep their place on the
        // word score.
        for word in wordItems where !ranked.contains(word.key) {
            let coverageShare = Double(word.terms.count) * invTermCount
            let length = word.group.kind == .meeting
                ? MeaningPassageRules.shortCharacters
                : Self.entryCharacters(word)
            let score = wordOnlyBase + wordOnlyShareWeight * word.score + coverageWeight * coverageShare
                - MeaningPassageRules.shortPenalty(characters: length)
            candidates.append(Candidate(
                key: word.key, score: score, strength: word.strength, datetime: word.group.datetime,
                position: nil, similarity: nil, terms: word.terms, word: word
            ))
        }

        let ordered = sorted(candidates, timeZone: timeZone)
        let top = ordered.first
        return Outcome(
            ordered: ordered,
            topSimilarity: top?.similarity,
            topLead: ordered.count > 1 ? ordered[0].score - ordered[1].score : nil,
            topTerms: top?.terms ?? .empty,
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

    /// An entry's length in Characters for the short-entry penalty. Hydrated
    /// text is counted the Swift way; SQLite's `length()` (code points) is
    /// only the fallback for an entry whose text was never loaded.
    static func entryCharacters(_ word: RankedSearchItem) -> Int {
        if let text = word.group.snippets.first?.text, !text.isEmpty { return text.count }
        return word.entryTextLength ?? 0
    }

    /// Passage ids whose text the given candidates show.
    static func detailIDs(_ candidates: ArraySlice<Candidate>, snapshot: MeaningSnapshot) -> [Int64] {
        candidates.compactMap { $0.position.map { snapshot.ids[$0] } }
    }

    /// The reply items for `candidates`, with snippets from `details`. A
    /// candidate whose passage text is gone (removed since the snapshot was
    /// read) falls back to its word match, or is left out.
    static func items(
        _ candidates: ArraySlice<Candidate>,
        snapshot: MeaningSnapshot,
        details: [Int64: MeaningStore.PassageDetail],
        speaker: String?,
        queryWords: [String],
        snippetsPerItem: Int
    ) -> [RankedSearchItem] {
        let speakerNames = speaker.map(names(for:))
        return candidates.compactMap { candidate -> RankedSearchItem? in
            let wordGroup = candidate.word?.resultGroup
            guard let position = candidate.position, let detail = details[snapshot.ids[position]] else {
                // Word-only: the word match as it is, on the shared scale.
                guard var group = wordGroup else { return nil }
                group.score = SearchScoring.displayed(candidate.score)
                return RankedSearchItem(group: group, score: candidate.score, strength: candidate.strength, terms: candidate.terms)
            }
            let item = snapshot.items[Int(snapshot.itemOf[position])]
            var group = meaningGroup(
                item: item, isSummary: snapshot.isSummary[position], detail: detail, speakerNames: speakerNames,
                queryWords: queryWords, snippetsPerItem: snippetsPerItem, wordSnippets: wordGroup?.snippets ?? []
            )
            group.score = SearchScoring.displayed(candidate.score)
            group.similarity = candidate.similarity.map(SearchScoring.displayed)
            if let word = candidate.word {
                group.match = .words
                group.matchedTerms = word.group.matchedTerms
            } else {
                group.match = .meaning
                let found = candidate.terms.sorted().compactMap { $0 < queryWords.count ? queryWords[$0] : nil }
                group.matchedTerms = found.isEmpty ? nil : found
            }
            return RankedSearchItem(group: group, score: candidate.score, strength: candidate.strength, terms: candidate.terms)
        }
    }

    /// Same key as `RankedSearchItem.key`: a meeting is one item, each
    /// dictation or writing entry is one item.
    static func itemKey(kind: ContextKind, filename: String, entryId: String?) -> String {
        "\(kind.rawValue)\u{1}\(filename)\u{1}\(entryId ?? "")"
    }

    static func names(for speaker: String) -> [String] {
        NameVariants.expandName(speaker).map { $0.lowercased() }
    }

    /// The word search's rule: the name or a variant, exactly or inside the
    /// label ("Jenny" finds "Jenny Wen"), ignoring case.
    static func speakerMatches(_ label: String, names: [String]) -> Bool {
        let lower = label.lowercased()
        return names.contains { lower == $0 || lower.contains($0) }
    }

    private static func meaningGroup(
        item: MeaningSnapshot.Item,
        isSummary: Bool,
        detail: MeaningStore.PassageDetail,
        speakerNames: [String]?,
        queryWords: [String],
        snippetsPerItem: Int,
        wordSnippets: [ContextSearchSnippet]
    ) -> ContextSearchGroup {
        let limit = max(1, snippetsPerItem)
        var snippets: [ContextSearchSnippet]
        switch item.kind {
        case .meeting where isSummary:
            snippets = [ContextSearchSnippet(
                text: "Summary: \(detail.text)", speaker: "Summary", speakerId: nil, timestamp: "Summary",
                sourceAppName: nil, delivery: nil
            )]
        case .meeting:
            let turns = speakerNames.map { names in detail.turns.filter { speakerMatches($0.speaker, names: names) } } ?? detail.turns
            snippets = pickTurns(turns, limit: limit, queryWords: queryWords).map {
                let seconds = Int($0.start)
                return ContextSearchSnippet(
                    text: $0.text, speaker: $0.speaker, speakerId: nil,
                    timestamp: String(format: "%d:%02d", seconds / 60, seconds % 60), sourceAppName: nil, delivery: nil
                )
            }
        default:
            snippets = [ContextSearchSnippet(
                text: detail.text, speaker: nil, speakerId: nil, timestamp: nil,
                sourceAppName: detail.sourceAppName, delivery: detail.delivery
            )]
        }
        // A meeting passage found by meaning alone, in an item that also
        // matched words elsewhere: show where the words are too.
        if item.kind == .meeting, snippets.count < limit, !wordSnippets.isEmpty {
            let shown = Set(snippets.map { "\($0.timestamp ?? "")\u{1}\($0.text)" })
            snippets += wordSnippets.filter { !shown.contains("\($0.timestamp ?? "")\u{1}\($0.text)") }.prefix(limit - snippets.count)
        }
        return ContextSearchGroup(
            kind: item.kind,
            title: item.kind == .meeting ? TranscriptLoader.fallbackMeetingTitle(forFilename: item.filename) : (detail.label ?? ""),
            filename: item.filename,
            entryId: item.entryId,
            date: item.date,
            datetime: item.datetime,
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
