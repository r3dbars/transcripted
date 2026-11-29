import Foundation

/// Keeps `search` snippets short. Word matching ranks an item by its best
/// passage, and for a long dictation or writing entry that passage is the
/// whole entry, which can run to thousands of characters. A snippet over the
/// cap is cut to the stretch that holds the most query words and marked
/// `truncated`, so a reply stays small and the caller knows to read the entry
/// for the rest. Every word the stretch was picked for is in the text shown.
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
    /// on a tie), cut at word boundaries, with a mark at each cut end. A word
    /// with inner punctuation ("follow-up") counts where its parts appear in
    /// order or joined ("followup").
    static func window(_ text: String, words: [String], limit: Int = maxCharacters) -> (text: String, truncated: Bool) {
        let characters = Array(text)
        guard limit > 0, characters.count > limit else { return (text, false) }

        var start = 0
        var end = limit
        if let span = bestSpan(wordHits(in: characters, words: words), limit: limit) {
            // Context ahead of the first word, as much as still leaves room
            // for the last one.
            start = max(0, span.first - min(leadCharacters, limit / 4, limit - (span.last - span.first)))
            end = min(characters.count, start + limit)
            if end == characters.count { start = max(0, end - limit) }
            if start > 0, let space = (start..<min(span.first, start + boundarySlack)).first(where: { characters[$0].isWhitespace }) {
                start = space + 1
            }
            if end < characters.count, let space = (max(span.last, end - boundarySlack)..<end).reversed().first(where: { characters[$0].isWhitespace }) {
                end = space
            }
        } else if let space = (max(0, limit - boundarySlack)..<limit).reversed().first(where: { characters[$0].isWhitespace }) {
            end = space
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

    private struct Token {
        let start: Int
        let end: Int
        let folded: [Character]
    }

    /// Where each query word appears. The index matches by stem, so a single
    /// word counts when it equals the query word, shares its first four
    /// letters ("pricing" finds "price"), or one is a prefix of the other of
    /// at least three letters ("fit" and "fitness").
    private static func wordHits(in characters: [Character], words: [String]) -> [Hit] {
        let targets = words.map { word in
            word.split { !($0.isLetter || $0.isNumber) }.map { Array(folded(String($0))) }
        }
        guard targets.contains(where: { !$0.isEmpty }) else { return [] }

        var tokens: [Token] = []
        var index = 0
        while index < characters.count {
            guard characters[index].isLetter || characters[index].isNumber else {
                index += 1
                continue
            }
            var end = index
            while end < characters.count, characters[end].isLetter || characters[end].isNumber { end += 1 }
            tokens.append(Token(start: index, end: end, folded: Array(folded(String(characters[index..<end])))))
            index = end
        }

        var hits: [Hit] = []
        for (position, token) in tokens.enumerated() {
            for (word, parts) in targets.enumerated() where !parts.isEmpty {
                if parts.count == 1 {
                    guard matches(token.folded, parts[0]) else { continue }
                    hits.append(Hit(start: token.start, end: token.end, word: word))
                } else if token.folded == parts.flatMap({ $0 }) {
                    hits.append(Hit(start: token.start, end: token.end, word: word))
                } else if position + parts.count <= tokens.count,
                          zip(tokens[position..<position + parts.count], parts).allSatisfy({ $0.folded == $1 }) {
                    hits.append(Hit(start: token.start, end: tokens[position + parts.count - 1].end, word: word))
                } else {
                    continue
                }
                break
            }
        }
        return hits
    }

    private static func matches(_ token: [Character], _ target: [Character]) -> Bool {
        if token == target { return true }
        let shorter = min(token.count, target.count)
        if shorter >= 4, token.prefix(4) == target.prefix(4) { return true }
        guard shorter >= 3 else { return false }
        return token.count < target.count ? target.starts(with: token) : token.starts(with: target)
    }

    private static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
    }

    /// The run of hits, at most `limit` characters from the first hit's start
    /// to the last hit's end, that holds the most distinct words (earliest on
    /// a tie). Every hit in it is shown.
    private static func bestSpan(_ hits: [Hit], limit: Int) -> (first: Int, last: Int)? {
        var best: (first: Int, last: Int, distinct: Int)?
        var last = 0
        var seen: [Int: Int] = [:]
        for first in hits.indices {
            if last < first {
                last = first
                seen = [:]
            }
            if seen.isEmpty { seen[hits[first].word] = 1 }
            while last + 1 < hits.count, hits[last + 1].end - hits[first].start <= limit {
                last += 1
                seen[hits[last].word, default: 0] += 1
            }
            if best == nil || seen.count > best!.distinct {
                best = (hits[first].start, hits[last].end, seen.count)
            }
            // Slide the window past `first`.
            if let count = seen[hits[first].word] {
                seen[hits[first].word] = count > 1 ? count - 1 : nil
            }
        }
        return best.map { ($0.first, $0.last) }
    }
}
