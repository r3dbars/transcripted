import Foundation

/// Pure rules for scoring and ordering word matches, shared by meetings,
/// dictation and writing so their scores sit on one scale.
///
/// - A term's weight is its inverse document frequency over every searchable
///   row in the library (utterances, summary documents, dictation and writing
///   entries), so rare words count more than common ones. A term that appears
///   nowhere gets the largest weight, so a query about something absent scores
///   low everywhere.
/// - A passage is one dictation or writing entry, one meeting summary, or a
///   window of up to `passageTurns` neighboring meeting turns. Its score is
///   the weighted share of the query's terms it contains.
/// - An item's score is its best passage's score, so a long recording gains
///   nothing from having many scattered lines.
enum SearchScoring {
    /// Neighboring meeting turns that count as one passage.
    static let passageTurns = 4
    /// Best-passage share at or above which `match_quality` is `strong`.
    static let strongShare = 0.5
    /// With two or more terms, an item needs at least this many of them in one
    /// passage, unless the one it has carries `singleTermShare` of the query.
    static let minimumTermsPerMatch = 2
    static let singleTermShare = 0.5

    /// BM25-style inverse document frequency; always positive.
    static func weight(documentFrequency: Int, totalRows: Int) -> Double {
        let df = Double(max(0, documentFrequency))
        let n = Double(max(totalRows, documentFrequency))
        return log(1 + (n - df + 0.5) / (df + 0.5))
    }

    /// Weighted share (0 to 1) of the query's terms present in `matched`.
    static func share(of matched: Set<Int>, weights: [Double]) -> Double {
        let total = weights.reduce(0, +)
        guard total > 0 else { return 0 }
        let found = matched.reduce(0.0) { $0 + (weights.indices.contains($1) ? weights[$1] : 0) }
        return min(1, found / total)
    }

    /// Whether a passage counts as a word match at all. One shared word out
    /// of several is not a match unless that word is most of the query.
    static func qualifies(matched: Set<Int>, share: Double, termCount: Int, requiresEveryTerm: Bool) -> Bool {
        guard !matched.isEmpty else { return false }
        if requiresEveryTerm { return matched.count >= termCount }
        if termCount < minimumTermsPerMatch { return true }
        return matched.count >= minimumTermsPerMatch || share >= singleTermShare
    }

    static func matchQuality(bestShare: Double?) -> SearchMatchQuality {
        guard let bestShare else { return .none }
        return bestShare >= strongShare ? .strong : .weak
    }

    /// One matching row of a meeting transcript. `position` orders turns
    /// within the meeting (consecutive rows are neighboring turns).
    struct Turn {
        let position: Int64
        let terms: Set<Int>
        let strength: Double
    }

    struct Passage {
        let share: Double
        let strength: Double
        let terms: Set<Int>
        /// Positions of the matching turns inside the passage.
        let positions: [Int64]
    }

    /// The best window of up to `passageTurns` neighboring turns: highest
    /// share, then strongest. Turns must be sorted by position.
    static func bestPassage(turns: [Turn], weights: [Double], turnsPerPassage: Int = passageTurns) -> Passage? {
        var best: Passage?
        for start in turns.indices {
            var terms: Set<Int> = []
            var strength = 0.0
            var positions: [Int64] = []
            for turn in turns[start...] {
                guard turn.position - turns[start].position < Int64(max(1, turnsPerPassage)) else { break }
                terms.formUnion(turn.terms)
                strength += turn.strength
                positions.append(turn.position)
            }
            let candidate = Passage(share: share(of: terms, weights: weights), strength: strength, terms: terms, positions: positions)
            if let current = best, !isBetter(candidate, than: current) { continue }
            best = candidate
        }
        return best
    }

    private static func isBetter(_ a: Passage, than b: Passage) -> Bool {
        a.share != b.share ? a.share > b.share : a.strength > b.strength
    }

    /// Scores shown to agents carry two decimals.
    static func displayed(_ value: Double) -> Double {
        (min(1, max(0, value)) * 100).rounded() / 100
    }
}

/// A scored search item before it is cut to the requested count.
struct RankedSearchItem {
    var group: ContextSearchGroup
    /// Unrounded score used for ordering.
    let score: Double
    /// Tiebreak among equal scores: FTS relevance of the best passage for word
    /// matches, unused for meaning matches.
    let strength: Double

    var key: String { "\(group.kind.rawValue)\u{1}\(group.filename)\u{1}\(group.entryId ?? "")" }
}

enum SearchOrdering {
    /// One list across kinds: score, then strength, then newer first, then a
    /// stable key so equal items never swap between calls. Times are read
    /// only for ties (meetings store local wall clock, entries UTC).
    static func sorted(_ items: [RankedSearchItem], timeZone: TimeZone = .current) -> [RankedSearchItem] {
        let parser = RecentContextInstantParser(timeZone: timeZone)
        var instants: [String: Date] = [:]
        func instant(_ datetime: String) -> Date {
            if let known = instants[datetime] { return known }
            let parsed = parser.date(from: datetime) ?? .distantPast
            instants[datetime] = parsed
            return parsed
        }
        return items.sorted { a, b in
            if a.score != b.score { return a.score > b.score }
            if a.strength != b.strength { return a.strength > b.strength }
            let first = instant(a.group.datetime), second = instant(b.group.datetime)
            if first != second { return first > second }
            return a.key < b.key
        }
    }
}
