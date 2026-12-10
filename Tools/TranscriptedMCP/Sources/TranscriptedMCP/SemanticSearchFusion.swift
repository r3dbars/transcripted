import Foundation

/// Which retrieval strategy a search runs.
///
/// - `hybrid` (default): rank by meaning plus a small bonus for the query's
///   words when the meaning index has vectors; otherwise word matching.
/// - `lexical`: word matching only, always.
/// - `semantic`: meaning similarity only.
enum SearchMode: String, Codable, Sendable {
    case lexical
    case semantic
    case hybrid
}

/// Builds one `search` reply from word matches and, when the meaning index
/// ran, meaning-ranked items (docs/proposals/hybrid-search-ranking-decision.md).
///
/// - No meaning run (lexical mode, no model, nothing usable in scope, a
///   pause after an unanswered query, the query could not be embedded, or
///   too many searches were already waiting for the embedder):
///   word matches only, judged by the word rule, exactly as word search alone.
/// - Meaning run: `MeaningRanking` already holds word-only items next to
///   meaning-ranked ones; `match_quality` is strong when the word rule holds
///   for the top result, or when its similarity is high and its passage holds
///   enough of the query; never while a query word is in no capture.
/// - `mode_used` says what ran and `semantic_ready` is true only when vectors
///   were used. `query_terms` and `missing_terms` always describe the words.
/// - `total_items_matched` counts captures with a word match plus captures
///   found by meaning at `MeaningRanking.floor` or above; `truncated` says
///   whether more than `count` of them exist.
enum SemanticSearchFusion {
    struct Request {
        let query: SearchQuery
        let requestedMode: SearchMode
        /// Nil when meaning search was not considered (lexical mode).
        let meaningState: MeaningState?
        let kind: ContextKind
        let speaker: String?
        let maxItems: Int
        /// The meaning index had vectors but the query could not be embedded.
        var queryEmbeddingFailed = false
        /// Meaning was skipped because a recent query went unanswered.
        var meaningPaused = false
        /// Meaning was skipped because other searches were already waiting
        /// for the embedder. Nothing failed.
        var meaningBusy = false
        /// Meetings are a search source (Transcripted › Agent), so the note
        /// may point a speaker-filtered search at them.
        var meetingsEnabled = true
    }

    /// One meaning run: the ranking and the reply items cut from it.
    struct MeaningRun {
        let outcome: MeaningRanking.Outcome
        let items: [RankedSearchItem]
    }

    static func reply(_ request: Request, words: WordSearchOutcome, meaning: MeaningRun?) -> ContextSearchResult {
        let count = max(1, request.maxItems)
        let modeUsed: SearchMode = meaning == nil ? .lexical : request.requestedMode
        let pool = meaning?.items ?? words.items
        let poolCount = meaning?.outcome.poolCount ?? words.items.count
        let results = pool.prefix(count).map(\.resultGroup)

        // Nothing searched means nothing is known to be missing.
        let missing = !words.searched ? [] : request.query.terms.indices
            .filter { !words.presentTerms.contains($0) }
            .map { request.query.terms[$0].word }
        let quality: SearchMatchQuality
        if let meaning {
            quality = meaningQuality(request, words: words, meaning: meaning, missingCount: missing.count)
        } else {
            quality = SearchScoring.matchQuality(
                top: words.items.first,
                termCount: request.query.terms.count,
                missingCount: missing.count,
                requiresEveryTerm: words.requiresEveryTerm
            )
        }

        return ContextSearchResult(
            results: Array(results),
            totalItemsMatched: max(poolCount, results.count),
            truncated: poolCount > results.count,
            modeUsed: modeUsed.rawValue,
            semanticReady: meaning != nil,
            matchQuality: quality.rawValue,
            note: note(request, words: words, meaning: meaning?.outcome, modeUsed: modeUsed, quality: quality, missing: missing),
            queryTerms: request.query.terms.map(\.word),
            missingTerms: missing,
            semanticProgress: request.meaningState?.progress
        )
    }

    /// `strong` needs every query word found somewhere in scope and a query
    /// that is not filler or common words only. Then: the word rule holds for
    /// the top result (hybrid), or its best passage is at least
    /// `strongSimilarity` similar, leads the next result by `strongLead`, and
    /// holds enough of the query by the word rule (two of its words, or the
    /// only one). `weak` for any other result; `none` with no result.
    static func meaningQuality(_ request: Request, words: WordSearchOutcome, meaning: MeaningRun, missingCount: Int) -> SearchMatchQuality {
        guard let top = meaning.items.first else { return .none }
        let termCount = request.query.terms.count
        guard missingCount == 0, !words.requiresEveryTerm, termCount > 0 else { return .weak }
        if request.requestedMode == .hybrid,
           let word = words.items.first(where: { $0.key == top.key }),
           SearchScoring.matchQuality(top: word, termCount: termCount, missingCount: missingCount, requiresEveryTerm: false) == .strong {
            return .strong
        }
        let holdsEnough = meaning.outcome.topTerms.count >= 2 || termCount == 1
        if holdsEnough,
           let similarity = meaning.outcome.topSimilarity, similarity >= MeaningRanking.strongSimilarity,
           (meaning.outcome.topLead ?? 1) >= MeaningRanking.strongLead {
            return .strong
        }
        return .weak
    }

    /// Present when the match is weak or absent, or when the mode fell back.
    private static func note(
        _ request: Request,
        words: WordSearchOutcome,
        meaning: MeaningRanking.Outcome?,
        modeUsed: SearchMode,
        quality: SearchMatchQuality,
        missing: [String]
    ) -> String? {
        if !words.searched {
            let skipped: String
            switch request.kind {
            case .writing: skipped = "writing"
            case .dictation: skipped = "dictation"
            case .meeting: skipped = "meeting"
            case .all: skipped = "dictation or writing"
            }
            guard request.meetingsEnabled else {
                return "The speaker filter applies to meeting turns only, and meetings are turned off in Transcripted › Agent, so no \(skipped) was searched. Drop speaker."
            }
            return "The speaker filter applies to meeting turns only, so no \(skipped) was searched. Drop speaker, or search meetings."
        }
        var parts: [String] = []
        if meaning == nil, let fallback = fallbackReason(request) {
            parts.append(fallback)
        }
        if request.query.isEmpty {
            parts.append("The query has no searchable words; use names, topics or distinctive terms.")
        } else {
            switch quality {
            case .none:
                parts.append("Nothing matched these words. That is not proof it was never said: try other words, a name or distinctive term, or a wider date range.")
                if !missing.isEmpty {
                    parts.append("No capture in scope contains: \(missing.joined(separator: ", ")).")
                }
            case .weak:
                if let meaning {
                    parts += meaningWeakReasons(request, meaning: meaning, missing: missing)
                } else {
                    parts += weakReasons(request, words: words, missing: missing)
                }
            case .strong:
                if !missing.isEmpty {
                    parts.append("No capture in scope contains: \(missing.joined(separator: ", ")).")
                }
            }
        }
        if modeUsed == .semantic, quality != .strong {
            parts.append("Results are ranked by meaning similarity alone.")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// Why meaning search did not run, when that is worth saying: always for
    /// `semantic`, and for `hybrid` only when vectors exist but the query
    /// could not be embedded (a missing model is explained by `status`).
    private static func fallbackReason(_ request: Request) -> String? {
        if request.queryEmbeddingFailed {
            return "Meaning search did not answer for this query, so this was a word search."
        }
        if request.meaningPaused {
            return "Meaning search is paused for a moment because the embedding process did not answer, so this was a word search."
        }
        if request.meaningBusy {
            return "Meaning search was busy with other searches sent at the same time, so this was a word search."
        }
        guard request.requestedMode == .semantic else { return nil }
        switch request.meaningState {
        case .modelMissing:
            return "Meaning search is off (the search model is not installed), so this was a word search."
        case .indexing where request.speaker == nil:
            return "Nothing in scope has been indexed for meaning yet, so this was a word search; word matches are the same either way."
        case .unavailable(let reason):
            var sentence = reason
            while sentence.hasSuffix(".") { sentence.removeLast() }
            return "Meaning search is unavailable (\(sentence)), so this was a word search."
        case .ready, .indexing, .none:
            if request.speaker != nil {
                return "With a speaker filter, meaning search reads only stretches that are nearly all that person's words, and none is in scope, so this was a word search."
            }
            return "Nothing in scope has a meaning index, so this was a word search."
        }
    }

    /// Why a meaning-ranked reply is weak.
    private static func meaningWeakReasons(_ request: Request, meaning: MeaningRanking.Outcome, missing: [String]) -> [String] {
        var reasons: [String] = []
        let thin = (meaning.topSimilarity ?? 0) < MeaningRanking.thinSimilarity
            && meaning.topTerms.count < min(2, max(1, request.query.terms.count))
        if thin {
            reasons.append("Thin evidence: the top results are only loosely related to the query and hold few of its words, so it may not be in the library. Read them before relying on them.")
        }
        if !missing.isEmpty {
            reasons.append("No capture in scope contains: \(missing.joined(separator: ", ")).")
        }
        if reasons.isEmpty {
            reasons.append("These are close in meaning or hold part of the query; read them before relying on them.")
        }
        return reasons
    }

    /// Why a word match is weak, in the words of the query.
    private static func weakReasons(_ request: Request, words: WordSearchOutcome, missing: [String]) -> [String] {
        var reasons: [String] = []
        if words.requiresEveryTerm {
            reasons.append("Only filler or very common words were searched, so every word was required; add a name, topic or distinctive term.")
        }
        if !missing.isEmpty {
            reasons.append("No capture in scope contains: \(missing.joined(separator: ", ")), so results match the other words only.")
        }
        if let top = words.items.first {
            let lacking = request.query.terms.indices
                .filter { words.presentTerms.contains($0) && !top.terms.contains($0) }
                .map { request.query.terms[$0].word }
            if !lacking.isEmpty {
                reasons.append("No single passage holds every query word; the top result lacks: \(lacking.joined(separator: ", ")).")
            }
        }
        if reasons.isEmpty {
            reasons.append("These are partial matches; read them before relying on them.")
        }
        return reasons
    }
}
