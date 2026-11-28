import Foundation

/// Keeps `search` snippets short. Word matching ranks an item by its best
/// passage, and for a long dictation or writing entry that passage is the
/// whole entry, which can run to thousands of characters. A snippet over the
/// cap is cut to the stretch that holds the most query words and marked
/// `truncated`, so a reply stays small and the caller knows to read the entry
/// for the rest.
enum SearchSnippetWindow {
    /// Longest snippet text a `search` reply returns, before the cut marks.
    static let maxCharacters = 400
    /// Text kept ahead of the first query word in the window, for context.
    private static let leadCharacters = 80
    /// How far a cut may move to land on a word boundary.
    private static let boundarySlack = 24
    private static let cutMark = "…"

    /// `text` unchanged when it fits; otherwise the window of at most `limit`
    /// characters holding the most distinct `words` (the earliest such window
    /// on a tie), cut at word boundaries, with a mark at each cut end.
    static func window(_ text: String, words: [String], limit: Int = maxCharacters) -> (text: String, truncated: Bool) {
        let characters = Array(text)
        guard limit > 0, characters.count > limit else { return (text, false) }

        let hits = wordHits(in: characters, words: words)
        var start = 0
        if let anchor = bestAnchor(hits, limit: limit) {
            start = max(0, anchor - min(leadCharacters, limit / 4))
        }
        var end = min(characters.count, start + limit)
        if end == characters.count { start = max(0, end - limit) }

        if start > 0 {
            let reach = min(end, start + boundarySlack)
            if let space = (start..<reach).first(where: { characters[$0].isWhitespace }) { start = space + 1 }
        }
        if end < characters.count {
            let reach = max(start, end - boundarySlack)
            if let space = (reach..<end).reversed().first(where: { characters[$0].isWhitespace }) { end = space }
        }
        guard start < end else { return (String(characters.prefix(limit)) + cutMark, true) }

        var cut = String(characters[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        if start > 0 { cut = cutMark + cut }
        if end < characters.count { cut += cutMark }
        return (cut, true)
    }

    /// Cuts every over-long snippet in a reply, in `results` and `loose_matches`.
    static func apply(to reply: inout ContextSearchResult, words: [String]) {
        trim(&reply.results, words: words)
        if var loose = reply.looseMatches {
            trim(&loose, words: words)
            reply.looseMatches = loose
        }
    }

    private static func trim(_ groups: inout [ContextSearchGroup], words: [String]) {
        for groupIndex in groups.indices {
            for snippetIndex in groups[groupIndex].snippets.indices {
                let cut = window(groups[groupIndex].snippets[snippetIndex].text, words: words)
                guard cut.truncated else { continue }
                groups[groupIndex].snippets[snippetIndex].text = cut.text
                groups[groupIndex].snippets[snippetIndex].truncated = true
            }
        }
    }

    private struct Hit {
        let start: Int
        let end: Int
        let word: Int
    }

    /// Where each query word appears. The index matches by stem, so a word
    /// counts when it equals the query word or shares its first four letters
    /// ("pricing" finds "price"); short query words must match exactly.
    private static func wordHits(in characters: [Character], words: [String]) -> [Hit] {
        let targets = words.map { Array(folded($0)) }.filter { !$0.isEmpty }
        guard !targets.isEmpty else { return [] }

        var hits: [Hit] = []
        var index = 0
        while index < characters.count {
            guard characters[index].isLetter || characters[index].isNumber else {
                index += 1
                continue
            }
            var end = index
            while end < characters.count, characters[end].isLetter || characters[end].isNumber { end += 1 }
            let token = Array(folded(String(characters[index..<end])))
            if let word = targets.firstIndex(where: { matches(token, $0) }) {
                hits.append(Hit(start: index, end: end, word: word))
            }
            index = end
        }
        return hits
    }

    private static func matches(_ token: [Character], _ target: [Character]) -> Bool {
        if token == target { return true }
        guard token.count >= 4, target.count >= 4 else { return false }
        return token.prefix(4) == target.prefix(4)
    }

    private static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
    }

    /// Start of the first hit in the window that holds the most distinct words.
    private static func bestAnchor(_ hits: [Hit], limit: Int) -> Int? {
        var best: (start: Int, distinct: Int)?
        for (offset, anchor) in hits.enumerated() {
            var seen: Set<Int> = []
            for hit in hits[offset...] {
                guard hit.end - anchor.start <= limit else { break }
                seen.insert(hit.word)
            }
            if best == nil || seen.count > best!.distinct {
                best = (anchor.start, seen.count)
            }
        }
        return best?.start
    }
}
