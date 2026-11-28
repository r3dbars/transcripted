import Foundation

/// The content words of a `search` query, turned into safe FTS5 phrases.
///
/// Matching is "any of the content words": function words and question filler
/// ("what did we decide about") are dropped and each remaining word becomes a
/// term. A term is a list of quoted FTS5 phrases that all count as that word:
/// the word itself, its camel-case split ("TideLine" also finds "tide line"),
/// and the joined form of a neighboring word pair ("tide line" also finds
/// "TideLine"). Words are built only from letters and digits, so FTS syntax in
/// user text (quotes, AND/OR/NOT/NEAR, `col:`, `*`, parentheses) is inert.
///
/// When every word is filler ("what did we say"), the query falls back to all
/// of its words and an item must contain every one of them, so filler alone
/// never matches the whole library.
struct SearchQuery: Equatable {
    struct Term: Equatable {
        /// Lowercased word, as reported in `query_terms`.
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
    /// Characters of the query that are read at all.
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
        let words = Self.words(in: String(raw.prefix(Self.maxQueryCharacters)))
        var content: [ParsedWord] = []
        var previous: String?
        for word in words {
            if Self.isContent(word.flat, previous: previous) {
                content.append(word)
            }
            previous = word.flat
        }
        let fellBack = content.isEmpty
        let kept = fellBack ? words.filter { !$0.flat.isEmpty } : content

        var terms: [Term] = []
        var positions: [Int] = []
        var seen: Set<String> = []
        for word in kept where seen.insert(word.flat).inserted {
            guard terms.count < Self.maxTerms else { break }
            var phrases = [Self.quoted(word.flat)]
            let camel = Self.camelCaseParts(of: word.original)
            if camel.count > 1 {
                phrases.append(Self.quoted(camel.joined(separator: " ")))
            }
            terms.append(Term(word: word.flat, phrases: phrases))
            positions.append(word.position)
        }

        // Neighboring words typed apart may be one word in the capture.
        if terms.count > 1 {
            for index in 1..<terms.count where positions[index] == positions[index - 1] + 1 {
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

    // MARK: - Words

    private struct ParsedWord {
        /// As typed (possessive dropped), for camel-case splitting.
        let original: String
        /// Lowercased, apostrophes removed.
        let flat: String
        /// Index among all words of the query.
        let position: Int
    }

    /// Runs of letters and digits, keeping apostrophes inside a word
    /// ("don't", "it's"). Everything else separates words.
    private static func words(in text: String) -> [ParsedWord] {
        var raw: [String] = []
        var current = ""
        var pendingApostrophe = false
        func flush() {
            if !current.isEmpty { raw.append(current) }
            current = ""
            pendingApostrophe = false
        }
        for character in text {
            if character.isLetter || character.isNumber {
                if pendingApostrophe { current.append("'") }
                pendingApostrophe = false
                current.append(character)
            } else if (character == "'" || character == "\u{2019}"), !current.isEmpty, !pendingApostrophe {
                pendingApostrophe = true
            } else {
                flush()
            }
        }
        flush()

        return raw.enumerated().map { position, word in
            var original = word
            if original.lowercased().hasSuffix("'s") {
                original.removeLast(2)
            }
            let flat = original.lowercased().replacingOccurrences(of: "'", with: "")
            return ParsedWord(original: original.replacingOccurrences(of: "'", with: ""), flat: flat, position: position)
        }
    }

    private static func isContent(_ flat: String, previous: String?) -> Bool {
        guard !flat.isEmpty, !stopWords.contains(flat) else { return false }
        let isNumber = flat.allSatisfy(\.isNumber)
        // "Nov 9": the day belongs to the date filter, not the words.
        if isNumber, let previous, monthWords.contains(previous) { return false }
        return isNumber || flat.count >= 2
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

    /// Words hold only letters and digits, so quoting can't be escaped.
    private static func quoted(_ text: String) -> String {
        "\"\(text)\""
    }

    // MARK: - Word lists

    private static let monthWords: Set<String> = [
        "january", "february", "march", "april", "may", "june", "july", "august",
        "september", "october", "november", "december",
        "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
    ]

    /// Function words, pronouns, auxiliaries, question words, filler, and the
    /// verbs and time words a question wraps around its topic ("what did I say
    /// yesterday about ..."). Contractions appear without the apostrophe.
    static let stopWords: Set<String> = {
        let groups = [
            "a an the this that these those some any each every all both either neither no not another other such own same",
            "i me my mine myself we us our ours ourselves you your yours yourself yourselves he him his himself she her",
            "hers herself it its itself they them their theirs themselves one ones someone something anything everything",
            "nothing anyone everyone somebody anybody everybody nobody",
            "am is are was were be been being have has had having do does did doing done can could will would shall",
            "should may might must",
            "im ive id ill youre youve youd youll hes shes weve wed well theyre theyve theyd theyll thats theres heres",
            "whats whos wheres whens whys hows isnt arent wasnt werent hasnt havent hadnt doesnt dont didnt wont",
            "wouldnt cant cannot couldnt shouldnt mustnt lets",
            "what which who whom whose when where why how whether",
            "about above across after against along among around at before behind below beneath beside between beyond",
            "by down during except for from in inside into like near of off on onto out outside over past since through",
            "throughout to toward towards under until up upon with within without via per",
            "and but or nor so yet if then than because while although though unless also as too",
            "just really very quite pretty actually basically maybe perhaps probably again ever always still even only",
            "already soon now there here else much many more most less least few lot lots",
            "um uh oh ok okay yeah yes yep hey hi hello gonna wanna gotta kinda sorta thing things stuff kind sort way bit",
            "say said says saying tell told telling talk talked talking talks mention mentioned mentions remember",
            "remembered recall recalled know knew think thought mean meant want wanted wants need needed get got getting",
            "go going gone went make made making put let",
            "today yesterday tomorrow tonight recently recent earlier later lately ago last next early late",
        ]
        return Set(groups.flatMap { $0.split(separator: " ").map(String.init) }).union(monthWords)
    }()
}
