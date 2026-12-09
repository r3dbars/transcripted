import Foundation

/// Compact bitmask for matched query term indexes (`0..<SearchQuery.maxTerms`,
/// at most 16 terms). Value type with zero heap allocations.
struct TermMask: Equatable, Hashable, ExpressibleByArrayLiteral {
    var bits: UInt16

    static let empty = TermMask(bits: 0)

    @inline(__always)
    init(bits: UInt16 = 0) {
        self.bits = bits
    }

    init(arrayLiteral elements: Int...) {
        var mask: UInt16 = 0
        for index in elements where index >= 0 && index < 16 {
            mask |= 1 << UInt16(index)
        }
        self.bits = mask
    }

    init<S: Sequence>(_ indices: S) where S.Element == Int {
        var mask: UInt16 = 0
        for index in indices where index >= 0 && index < 16 {
            mask |= 1 << UInt16(index)
        }
        self.bits = mask
    }

    @inline(__always) var isEmpty: Bool { bits == 0 }
    @inline(__always) var count: Int { bits.nonzeroBitCount }

    @inline(__always)
    func contains(_ index: Int) -> Bool {
        index >= 0 && index < 16 && (bits & (1 << UInt16(index))) != 0
    }

    @inline(__always)
    mutating func insert(_ index: Int) {
        guard index >= 0 && index < 16 else { return }
        bits |= 1 << UInt16(index)
    }

    @inline(__always)
    func union(_ other: TermMask) -> TermMask {
        TermMask(bits: bits | other.bits)
    }

    @inline(__always)
    mutating func formUnion(_ other: TermMask) {
        bits |= other.bits
    }

    @inline(__always)
    func subtracting(_ other: TermMask) -> TermMask {
        TermMask(bits: bits & ~other.bits)
    }

    /// Set bit indexes in ascending order (`0, 1, ...`).
    func sorted() -> [Int] {
        var result: [Int] = []
        result.reserveCapacity(count)
        var rem = bits
        while rem != 0 {
            result.append(rem.trailingZeroBitCount)
            rem &= rem &- 1
        }
        return result
    }
}

/// Pure rules for scoring and ordering word matches, shared by meetings,
/// dictation and writing so their scores sit on one scale.
///
/// - A term's weight is its inverse document frequency over every searchable
///   row in the library (utterances, summary documents, dictation and writing
///   entries, and one row per meeting for its named speakers), so rare words
///   count more than common ones.
/// - A term that appears in no capture in scope weighs nothing: it is left out
///   of every score's denominator and reported in `missing_terms`.
/// - A term found in a large share of the rows in scope is a common word, in
///   any language. It adds to a score but cannot make an item a match alone.
/// - A passage is one dictation or writing entry, one meeting summary, or a
///   window of up to `passageTurns` neighboring meeting turns. Its score is
///   the weighted share of the query's terms it contains. An item matches
///   when one passage holds at least one term that is not common.
/// - An item's score is its best matching passage's score, so a long recording
///   gains nothing from having many scattered lines.
enum SearchScoring {
    /// Neighboring meeting turns that count as one passage.
    static let passageTurns = 4
    /// Best-passage share at or above which `match_quality` can be `strong`.
    static let strongShare = 0.6
    /// A term in at least this share of the rows in scope, and in at least
    /// `commonMinimumRows` of them, is a common word. The row floor keeps a
    /// small library from calling every word common.
    static let commonShare = 0.1
    static let commonMinimumRows = 50

    /// BM25-style inverse document frequency; always positive.
    static func weight(documentFrequency: Int, totalRows: Int) -> Double {
        let df = Double(max(0, documentFrequency))
        let n = Double(max(totalRows, documentFrequency))
        return log(1 + (n - df + 0.5) / (df + 0.5))
    }

    static func isCommon(documentFrequency: Int, rowsInScope: Int) -> Bool {
        documentFrequency >= commonMinimumRows && Double(documentFrequency) >= commonShare * Double(rowsInScope)
    }

    /// Weighted share (0 to 1) of the query's terms present in `matched`.
    /// Summed in term order, never set order, so two items holding the same
    /// terms get the same score bit for bit in every process and ties break
    /// the same way whatever `count` is.
    static func share(of matched: TermMask, weights: [Double]) -> Double {
        let total = weights.reduce(0, +)
        guard total > 0 else { return 0 }
        return share(of: matched, weights: weights, totalWeight: total)
    }

    @inline(__always)
    static func share(of matched: TermMask, weights: [Double], totalWeight: Double) -> Double {
        guard totalWeight > 0, matched.bits != 0 else { return 0 }
        var found = 0.0
        var rem = matched.bits
        let limit = weights.count
        while rem != 0 {
            let index = rem.trailingZeroBitCount
            if index < limit { found += weights[index] }
            rem &= rem &- 1
        }
        return min(1, found / totalWeight)
    }

    static func share(of matched: Set<Int>, weights: [Double]) -> Double {
        share(of: TermMask(matched), weights: weights)
    }

    /// `strong` needs every term found somewhere in scope, a best passage at
    /// or above `strongShare` holding at least two of the terms (or the only
    /// one), and a query that was not filler or common words only.
    static func matchQuality(top: RankedSearchItem?, termCount: Int, missingCount: Int, requiresEveryTerm: Bool) -> SearchMatchQuality {
        guard let top else { return .none }
        let holdsEnough = top.terms.count >= 2 || termCount == 1
        let strong = !requiresEveryTerm && missingCount == 0 && top.score >= strongShare && holdsEnough
        return strong ? .strong : .weak
    }

    /// One matching row of a meeting transcript. `position` orders turns
    /// within the meeting (consecutive rows are neighboring turns).
    struct Turn {
        let position: Int64
        let terms: TermMask
        let strength: Double
    }

    struct Passage {
        let share: Double
        let strength: Double
        let terms: TermMask
        /// Positions of the matching turns inside the passage.
        let positions: [Int64]
    }

    /// The best window of up to `passageTurns` neighboring turns that counts
    /// as a match: highest share, then strongest. `extra` terms hold for every
    /// window (a named speaker of the meeting). Turns must be sorted by
    /// position.
    static func bestPassage(
        turns: [Turn],
        profile: TermProfile,
        extra: TermMask = .empty,
        turnsPerPassage: Int = passageTurns
    ) -> Passage? {
        let windowSpan = Int64(max(1, turnsPerPassage))
        let count = turns.count
        var hasBest = false
        var bestStart = 0
        var bestEnd = 0
        var bestShare = 0.0
        var bestStrength = 0.0
        var bestTerms = TermMask.empty

        for start in 0..<count {
            let startPos = turns[start].position
            var terms = extra
            var strength = 0.0
            var end = start
            while end < count {
                let turn = turns[end]
                guard turn.position - startPos < windowSpan else { break }
                terms.formUnion(turn.terms)
                strength += turn.strength
                end += 1
            }
            guard profile.qualifies(terms) else { continue }
            let share = profile.share(terms)
            if hasBest {
                if share < bestShare || (share == bestShare && strength <= bestStrength) {
                    continue
                }
            }
            hasBest = true
            bestStart = start
            bestEnd = end
            bestShare = share
            bestStrength = strength
            bestTerms = terms
        }

        guard hasBest else { return nil }
        var positions: [Int64] = []
        positions.reserveCapacity(bestEnd - bestStart)
        for index in bestStart..<bestEnd {
            positions.append(turns[index].position)
        }
        return Passage(share: bestShare, strength: bestStrength, terms: bestTerms, positions: positions)
    }

    /// Scores shown to agents carry two decimals.
    static func displayed(_ value: Double) -> Double {
        (min(1, max(0, value)) * 100).rounded() / 100
    }
}

/// What one query's terms look like in the scope searched, known once the
/// candidates are read.
struct TermProfile {
    /// Library-wide weights, zero for a term absent from the scope.
    let weights: [Double]
    /// Precomputed sum of `weights`.
    let totalWeight: Double
    /// Terms found in a large share of the rows in scope.
    let common: TermMask
    /// Filler or common words only: an item must hold every term.
    let requiresEveryTerm: Bool

    init(libraryWeights: [Double], present: TermMask, common: TermMask, fellBackToFiller: Bool) {
        let mapped = libraryWeights.indices.map { present.contains($0) ? libraryWeights[$0] : 0 }
        self.weights = mapped
        self.totalWeight = mapped.reduce(0, +)
        self.common = common
        let everyTermCommon = !libraryWeights.isEmpty && libraryWeights.indices.allSatisfy(common.contains)
        requiresEveryTerm = fellBackToFiller || everyTermCommon
    }

    var termCount: Int { weights.count }

    @inline(__always)
    func share(_ matched: TermMask) -> Double {
        SearchScoring.share(of: matched, weights: weights, totalWeight: totalWeight)
    }

    /// One term that is not common is enough; filler-only and common-only
    /// queries need every term.
    @inline(__always)
    func qualifies(_ matched: TermMask) -> Bool {
        guard !matched.isEmpty else { return false }
        if requiresEveryTerm { return matched.count >= termCount }
        return (matched.bits & ~common.bits) != 0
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
    /// Indexes of the query terms the best passage holds (word matches).
    var terms: TermMask = .empty
    /// Source SQLite rowid for dictation/writing entries hydrated after ranking.
    var entryRowID: Int64? = nil
    /// Character count of the entry's text (`length(e.text)`) so hybrid ranking
    /// computes `shortPenalty` without loading full text payloads up front.
    var entryTextLength: Int? = nil

    /// Captures only word-snapshot values when meaning ranking may promote
    /// this meeting. Resolve once the final result prefix is known.
    var deferredMeetingSnippets: (() -> [ContextSearchSnippet])?

    var resultGroup: ContextSearchGroup {
        guard let deferredMeetingSnippets else { return group }
        var result = group
        result.snippets = deferredMeetingSnippets()
        return result
    }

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
