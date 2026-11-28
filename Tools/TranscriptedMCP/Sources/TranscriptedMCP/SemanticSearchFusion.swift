import Foundation

/// Whether meaning search can run right now.
enum SemanticSearchState: String, Codable {
    /// The meaning index is loaded and answering.
    case ready
    /// The server just started, another server holds the embedding lock, or
    /// an embedding pass is running. Word search is unaffected.
    case loading
    /// No embedding backend on this host (for example missing OS language
    /// assets). Every search is a word search.
    case unavailable
}

/// Builds one `search` reply from word matches and meaning matches, under
/// ranking contract B (docs/proposals/hybrid-search-ranking-decision.md):
///
/// - `hybrid` and `lexical`: `results` holds word matches only, in one list
///   across kinds. Meaning-only items never displace or mix into them. In
///   `hybrid`, up to `maxLooseMatches` meaning-only items at or above
///   `looseMatchFloor` go to `loose_matches`, and only when word matches are
///   fewer than the requested count.
/// - `semantic`: `results` holds meaning matches, flagged `"match": "meaning"`.
///   With no meaning search available it falls back to word matches and says so.
/// - `match_quality`, `query_terms` and `missing_terms` always describe the
///   word matches, whatever the mode.
enum SemanticSearchFusion {
    static let maxLooseMatches = 3
    /// Cosine similarity a meaning-only item needs to be offered as a loose
    /// match. The on-device sentence embedding ranks by sentence shape more
    /// than topic: on the evaluation question sets no floor separated right
    /// answers from unrelated lines, so the floor sits above anything it
    /// produces and `loose_matches` stays empty by default. A better
    /// embedding model can lower it.
    static let looseMatchFloor = 1.01

    struct Request {
        let query: SearchQuery
        let requestedMode: SearchMode
        let semanticState: SemanticSearchState
        let kind: ContextKind
        let speaker: String?
        let maxItems: Int
        var looseMatchFloor: Double = SemanticSearchFusion.looseMatchFloor
    }

    /// `meaning` is nil when no meaning search ran (lexical mode, not ready,
    /// or nothing in scope has vectors). Both lists must already be ordered.
    static func reply(_ request: Request, words: WordSearchOutcome, meaning: [RankedSearchItem]?) -> ContextSearchResult {
        let count = max(1, request.maxItems)
        let modeUsed: SearchMode
        switch request.requestedMode {
        case .lexical: modeUsed = .lexical
        case .hybrid: modeUsed = meaning == nil ? .lexical : .hybrid
        case .semantic: modeUsed = meaning == nil ? .lexical : .semantic
        }

        let pool = modeUsed == .semantic ? (meaning ?? []) : words.items
        let results = pool.prefix(count).map(\.group)

        var loose: [ContextSearchGroup]?
        if modeUsed == .hybrid, let meaning, words.items.count < count {
            let wordKeys = Set(words.items.map(\.key))
            let picked = meaning
                .filter { !wordKeys.contains($0.key) && $0.score >= request.looseMatchFloor }
                .prefix(maxLooseMatches)
                .map(\.group)
            loose = picked.isEmpty ? nil : Array(picked)
        }

        let quality = SearchScoring.matchQuality(bestShare: words.items.first?.score)
        let missing = request.query.terms.indices
            .filter { !words.presentTerms.contains($0) }
            .map { request.query.terms[$0].word }

        return ContextSearchResult(
            results: Array(results),
            totalItemsMatched: pool.count,
            truncated: pool.count > results.count,
            modeUsed: modeUsed.rawValue,
            semanticReady: request.semanticState == .ready,
            matchQuality: quality.rawValue,
            note: note(request, modeUsed: modeUsed, ranMeaning: meaning != nil, quality: quality, missing: missing, hasLoose: loose != nil),
            queryTerms: request.query.terms.map(\.word),
            missingTerms: missing,
            looseMatches: loose
        )
    }

    /// Present when the word match is weak or absent, or when the mode fell back.
    private static func note(
        _ request: Request,
        modeUsed: SearchMode,
        ranMeaning: Bool,
        quality: SearchMatchQuality,
        missing: [String],
        hasLoose: Bool
    ) -> String? {
        var parts: [String] = []
        if request.requestedMode != .lexical, !ranMeaning {
            let embeddedKindsInScope = request.kind.includes(.meeting)
                || (request.kind.includes(.dictation) && request.speaker == nil)
            if !embeddedKindsInScope {
                parts.append("Writing has no meaning index, so this was a word search.")
            } else if request.semanticState == .unavailable {
                parts.append("Meaning search is unavailable on this Mac, so this was a word search.")
            } else {
                parts.append("Meaning search is still loading, so this was a word search; word matches are the same either way.")
            }
        }
        if request.query.isEmpty {
            parts.append("The query has no searchable words; use names, topics or distinctive terms.")
        } else {
            switch quality {
            case .none:
                parts.append("Nothing matched these words. That is not proof it was never said: try other words, a name or distinctive term, or a wider date range.")
            case .weak:
                parts.append("No single passage holds half of the query, so these are partial matches; read them before relying on them.")
            case .strong:
                break
            }
            if quality != .strong, !missing.isEmpty {
                parts.append("No capture in scope contains: \(missing.joined(separator: ", ")).")
            }
        }
        if hasLoose {
            parts.append("loose_matches are meaning-only guesses, not word matches.")
        }
        if request.speaker != nil, request.kind == .dictation || request.kind == .writing {
            parts.append("speaker filters meeting turns only, so \(request.kind == .writing ? "writing" : "dictation") was not searched.")
        }
        if modeUsed == .semantic, quality != .strong {
            parts.append("results are meaning matches ranked by similarity; match_quality describes word matches.")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}
