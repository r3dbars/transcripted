import Foundation

/// The content words of a `search` query, turned into safe FTS5 phrases.
///
/// Matching is "any of the content words": function words and question filler
/// ("what did we decide about") are dropped and each remaining word becomes a
/// term. A term is a list of quoted FTS5 phrases that all count as that word:
/// the word itself, its camel-case split ("TideLine" also finds "tide line"),
/// and the joined form of a neighboring word pair ("tide line" also finds
/// "TideLine").
///
/// A word with punctuation between its letters or digits ("o'clock",
/// "follow-up", "1.1.78", "gpt-4", "dana@example.com") is one term. The index
/// splits it at the punctuation, so its phrases are the parts in order
/// ("o clock", "1 1 78") and the parts joined ("oclock", "followup"). Phrases
/// are built only from letters and digits, so FTS syntax in user text (quotes,
/// AND/OR/NOT/NEAR, `col:`, `*`, parentheses) is inert.
///
/// When every word is filler ("what did we say"), the query falls back to all
/// of its words and an item must contain every one of them, so filler alone
/// never matches the whole library.
struct SearchQuery: Equatable {
    struct Term: Equatable {
        /// Lowercased word as typed ("o'clock", "1.1.78"), as reported in
        /// `query_terms`. A possessive "'s" is dropped.
        let word: String
        /// Quoted FTS5 phrases that count as this word. Never empty.
        var phrases: [String]

        /// `"a" OR "b"`, ready for a MATCH argument.
        var matchExpression: String { phrases.joined(separator: " OR ") }
    }

    let terms: [Term]
    /// True when the query was all filler and fell back to every word.
    let requiresEveryTerm: Bool

    /// A pasted paragraph keeps its first terms only; each term costs one
    /// lookup per table.
    static let maxTerms = 16
    /// Characters of the query that are read at all, and the most text a
    /// meaning search hands the embedder.
    static let maxQueryCharacters = 4_000
    /// Longest joined neighbor pair tried as one word.
    private static let maxJoinedLength = 24

    var isEmpty: Bool { terms.isEmpty }

    /// Every term's phrases ORed, optionally behind an FTS5 column filter.
    func matchExpression(columns: [String]? = nil) -> String? {
        guard !terms.isEmpty else { return nil }
        let expression = terms.map(\.matchExpression).joined(separator: " OR ")
        return Self.filtered(expression, columns: columns)
    }

    /// One term's phrases, optionally behind an FTS5 column filter.
    func matchExpression(forTermAt index: Int, columns: [String]? = nil) -> String {
        Self.filtered(terms[index].matchExpression, columns: columns)
    }

    private static func filtered(_ expression: String, columns: [String]?) -> String {
        guard let columns, !columns.isEmpty else { return expression }
        return "{\(columns.joined(separator: " "))} : (\(expression))"
    }

    init(_ raw: String) {
        let text = String(raw.prefix(Self.maxQueryCharacters))
        let tokens = Self.tokens(in: text)
        let casing = QueryCasing(tokens)
        var content: [Token] = []
        var previous: Token?
        for token in tokens {
            if let kept = Self.contentForm(of: token, previous: previous, casing: casing) {
                content.append(kept)
            }
            previous = token
        }
        let fellBack = content.isEmpty
        let kept = fellBack ? tokens : content

        var terms: [Term] = []
        var positions: [Int] = []
        var simple: [Bool] = []
        var seen: Set<String> = []
        for token in kept where seen.insert(token.word).inserted {
            guard terms.count < Self.maxTerms else { break }
            terms.append(Term(word: token.word, phrases: Self.phrases(for: token)))
            positions.append(token.position)
            simple.append(token.parts.count == 1)
        }

        // Neighboring words typed apart may be one word in the capture.
        if terms.count > 1 {
            for index in 1..<terms.count where positions[index] == positions[index - 1] + 1 && simple[index] && simple[index - 1] {
                let joined = terms[index - 1].word + terms[index].word
                guard joined.count <= Self.maxJoinedLength else { continue }
                let phrase = Self.quoted(joined)
                for side in [index - 1, index] where !terms[side].phrases.contains(phrase) {
                    terms[side].phrases.append(phrase)
                }
            }
        }

        self.terms = terms
        self.requiresEveryTerm = fellBack && !terms.isEmpty
    }

    // MARK: - Tokens

    /// One word of the query: letter-and-digit runs joined by inner
    /// punctuation.
    private struct Token {
        /// The runs as typed ("O", "Brien").
        var parts: [String]
        /// The punctuation between neighboring parts, normalized.
        var joiners: [Character]
        /// Index among all tokens of the query.
        let position: Int
        /// First word of the query or of a sentence in it.
        let startsSentence: Bool

        /// Lowercased with its punctuation ("o'brien", "1.1.78").
        var word: String {
            var text = parts[0]
            for (joiner, part) in zip(joiners, parts.dropFirst()) {
                text.append(joiner)
                text += part
            }
            return text.lowercased()
        }

        /// Lowercased parts with nothing between them ("obrien", "1178").
        var flat: String { parts.joined().lowercased() }

        /// Without a trailing possessive or contraction "'s".
        var withoutPossessive: Token? {
            guard parts.count > 1, joiners.last == "'", parts.last?.lowercased() == "s" else { return nil }
            var copy = self
            copy.parts.removeLast()
            copy.joiners.removeLast()
            return copy
        }
    }

    /// Punctuation that joins two runs into one word when it sits between a
    /// letter or digit on each side.
    private static let joinerCharacters: [Character: Character] = [
        "'": "'", "\u{2019}": "'", "\u{2018}": "'",
        "-": "-", "\u{2010}": "-", "\u{2011}": "-",
        ".": ".", "@": "@", ":": ":", "/": "/", "_": "_",
    ]
    private static let sentenceEnds: Set<Character> = [".", "?", "!", "\u{00BF}", "\u{00A1}", "\n"]

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }

    private static func tokens(in text: String) -> [Token] {
        let characters = Array(text)
        var tokens: [Token] = []
        var index = 0
        var sentenceStart = true
        while index < characters.count {
            guard isWordCharacter(characters[index]) else {
                if sentenceEnds.contains(characters[index]) { sentenceStart = true }
                index += 1
                continue
            }
            var parts: [String] = []
            var joiners: [Character] = []
            var current = ""
            while index < characters.count {
                let character = characters[index]
                if isWordCharacter(character) {
                    current.append(character)
                    index += 1
                } else if let joiner = joinerCharacters[character],
                          index + 1 < characters.count, isWordCharacter(characters[index + 1]) {
                    parts.append(current)
                    joiners.append(joiner)
                    current = ""
                    index += 1
                } else {
                    break
                }
            }
            parts.append(current)
            tokens.append(Token(parts: parts, joiners: joiners, position: tokens.count, startsSentence: sentenceStart))
            sentenceStart = false
        }
        return tokens
    }

    /// Whether the query is typed in all capitals or in Title Case, where
    /// capitals say nothing about which words are names.
    private struct QueryCasing {
        let allCaps: Bool
        let titleCase: Bool

        init(_ tokens: [Token]) {
            let letters = tokens.flatMap { $0.parts.joined() }.filter(\.isLetter)
            allCaps = !letters.isEmpty && !letters.contains(where: \.isLowercase)
            let initials = tokens.compactMap { $0.parts[0].first }.filter(\.isLetter)
            titleCase = !initials.isEmpty && !initials.contains(where: \.isLowercase)
        }
    }

    /// The token as a content word, or nil when it is filler.
    private static func contentForm(of token: Token, previous: Token?, casing: QueryCasing) -> Token? {
        if SearchStopWords.contains(token.word) {
            return keepsCapitalized(token, casing: casing) ? token : nil
        }
        let base = token.withoutPossessive ?? token
        let flat = base.flat
        let isNumber = base.parts.count == 1 && flat.allSatisfy(\.isNumber)
        // "Nov 9": the day belongs to the date filter, not the words.
        if isNumber, let previous, SearchStopWords.months.contains(previous.word) { return nil }
        let longEnough = isNumber || flat.count >= 2 || flat.unicodeScalars.contains { !$0.isASCII }
        guard longEnough else { return nil }
        if SearchStopWords.contains(base.word) {
            return keepsCapitalized(base, casing: casing) ? base : nil
        }
        return base
    }

    /// A listed word still counts when its capitals mark a name or an
    /// acronym: "US", "IT", or "Will" in "what did Will say".
    private static func keepsCapitalized(_ token: Token, casing: QueryCasing) -> Bool {
        guard token.parts.count == 1 else { return false }
        let word = token.parts[0]
        guard word.count >= 2, word.allSatisfy(\.isLetter), !SearchStopWords.neverNames.contains(word.lowercased()) else { return false }
        if !casing.allCaps, !word.contains(where: \.isLowercase) { return true }
        guard !casing.titleCase, !token.startsSentence, let first = word.first else { return false }
        return first.isUppercase
    }

    // MARK: - Phrases

    private static func phrases(for token: Token) -> [String] {
        let lower = token.parts.map { $0.lowercased() }
        var phrases = [quoted(lower.joined(separator: " "))]
        if lower.count > 1 {
            // "U.S." joined is "us", a different word; initials keep their parts.
            if lower.contains(where: { $0.count > 1 }) {
                phrases.append(quoted(token.flat))
            }
            // "l'équipe" also finds "équipe".
            if token.joiners.first == "'", SearchStopWords.elisions.contains(lower[0]) {
                phrases.append(quoted(lower.dropFirst().joined(separator: " ")))
            }
        }
        let camel = token.parts.flatMap(camelCaseParts)
        if camel.count > lower.count {
            phrases.append(quoted(camel.joined(separator: " ")))
        }
        var seen: Set<String> = []
        return phrases.filter { seen.insert($0).inserted }
    }

    /// "TideLine" -> ["tide", "line"]; a word without an inner capital stays one part.
    private static func camelCaseParts(of word: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var previousWasLower = false
        for character in word {
            if character.isUppercase, previousWasLower, !current.isEmpty {
                parts.append(current)
                current = ""
            }
            current.append(character)
            previousWasLower = character.isLowercase
        }
        if !current.isEmpty { parts.append(current) }
        return parts.map { $0.lowercased() }
    }

    /// Phrases hold only letters, digits and spaces, so quoting can't be escaped.
    private static func quoted(_ text: String) -> String {
        "\"\(text)\""
    }
}
