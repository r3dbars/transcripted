import Foundation
import NaturalLanguage

struct DictationFillerCleanupResult: Equatable, Sendable {
    let text: String
    let removedCount: Int
    let changed: Bool
}

enum DictationFillerCleanupPolicy {
    private static let fillerWord = #"(?:[Uu]m+|[Uu]h+|[Aa]h+|[Ee]r+|[Ee]rm+|[Hh]m+|[Hh]mm+)"#
    /// A filler ends at a non-word character, but not at a hyphen that joins it to a word
    /// ("uh-huh", "uh-oh" are answers, not hesitations).
    private static let fillerEnd = #"(?![\p{L}\p{N}_])(?!-\p{L})"#
    /// Matches standalone spoken fillers ("um", "uh", etc.), including comma-wrapped ", um, " so
    /// no orphaned comma is left behind, while never swallowing sentence-ending `.!?` or `\n`.
    private static let fillerRegex = try? NSRegularExpression(
        pattern: #"(?:(,[ \t]+)|([ \t]+)(?=\#(fillerWord)\#(fillerEnd)[,;:]*(?:-(?!\p{L}))*[ \t]*(?:[.!?\n\r]|$))|(?<!\S))(\#(fillerWord))\#(fillerEnd)[,;:]*(?:-(?!\p{L}))*[ \t]*"#
    )
    /// Every filler word, for reading a take's language without them.
    private static let anyFillerRegex = try? NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}_])\#(fillerWord)\#(fillerEnd)"#
    )
    /// "um", "er", "erm" and "ah" are also real words ("Er kommt um drei", "Det er fint",
    /// "um carro"), so they only go when the take isn't clearly another language.
    /// "uh", "hm" and "hmm" go in any language.
    private static let ambiguousFillerRegex = try? NSRegularExpression(
        pattern: #"^(?:[Uu]m+|[Aa]h+|[Ee]r+|[Ee]rm+)$"#
    )
    /// The second word of a paired answer ("uh huh", "uh oh"): its "uh" stays.
    private static let pairedAnswerSecondWords: Set<String> = ["huh", "oh"]
    /// The first word of "mm hmm": its "hmm" stays.
    private static let pairedAnswerFirstWords: Set<String> = ["mm", "mmm", "mhm"]
    /// How sure the language read must be before "um"/"er" count as words.
    private static let otherLanguageConfidence = 0.8
    private static let leadingStrayDotRegex = try? NSRegularExpression(
        pattern: #"^\.(?!\.)[ \t]+"#
    )
    private static let leadingOpenerRegex = try? NSRegularExpression(
        pattern: #"(?i)^\s*(?:ok|okay|alright|all\s+right|so|well)[,.;:!?-]+\s*"#
    )
    private static let duplicateWordRegex = try? NSRegularExpression(
        pattern: #"(?i)(?<![\p{L}\p{N}_])(i)(?:[ \t]+\1)+(?![\p{L}\p{N}_])"#
    )
    private static let punctuationSpacingRegex = try? NSRegularExpression(
        pattern: #"\s+([,.;:!?])"#
    )
    private static let repeatedWhitespaceRegex = try? NSRegularExpression(
        pattern: #"[ \t]{2,}"#
    )
    private static let sentenceEndCharacters = CharacterSet(charactersIn: ".!?。！？")
    private static let protectedCharacters = CharacterSet(charactersIn: "`#[]{}<>|\\/@")
    private static let trailingPauseCharacters = CharacterSet(charactersIn: ",;:-")
    private static let openerTrimCharacters = CharacterSet(charactersIn: ",.;:!?-")
    private static let speechlessCharacters = CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines)

    static func clean(_ text: String, protectedTerms: Set<String> = []) -> DictationFillerCleanupResult {
        let original = text
        var working = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !working.isEmpty else {
            return DictationFillerCleanupResult(text: working, removedCount: 0, changed: false)
        }

        var removedCount = 0
        working = removingStandaloneFillers(from: working, removedCount: &removedCount, protectedTerms: protectedTerms)
        // Only fillers (and their punctuation) were said: empty, so no-speech handling runs
        // instead of pasting a lone "." or "?".
        if removedCount > 0, !working.unicodeScalars.contains(where: { !speechlessCharacters.contains($0) }) {
            return DictationFillerCleanupResult(text: "", removedCount: removedCount, changed: true)
        }
        working = removingLeadingOpenerIfSafe(from: working, removedCount: &removedCount, protectedTerms: protectedTerms)
        working = collapsingDuplicateWords(in: working, removedCount: &removedCount)
        working = normalizeSpacing(in: working)
        working = addFinalPunctuationIfSafe(to: working)
        let spoken = DictationSpokenCleanupRules.apply(to: working, protectedTerms: protectedTerms)
        working = spoken.text
        removedCount += spoken.removedCount

        // If Pass 2 removed a leading filler/hedge (e.g. "Basically, okay, we should…"),
        // strip any newly exposed leading opener so a second clean() call stays idempotent.
        if spoken.removedCount > 0 {
            let beforeOpener = working
            working = removingLeadingOpenerIfSafe(from: working, removedCount: &removedCount, protectedTerms: protectedTerms)
            if working != beforeOpener {
                working = DictationSpokenCleanupRules.capitalizeSentenceStarts(in: working, protectedTerms: protectedTerms)
            }
        }

        let changed = working != original.trimmingCharacters(in: .whitespacesAndNewlines) || removedCount > 0
        return DictationFillerCleanupResult(text: working, removedCount: removedCount, changed: changed)
    }

    private static func removingStandaloneFillers(
        from text: String,
        removedCount: inout Int,
        protectedTerms: Set<String>
    ) -> String {
        guard let fillerRegex else { return text }
        let ns = text as NSString
        let matches = fillerRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var ambiguousFillersAreFillers: Bool?
        var removedAtStart = false
        var output = text
        for match in matches.reversed() {
            let wordRange = match.range(at: 3)
            let fillerWordText = ns.substring(with: wordRange)
            if !protectedTerms.isEmpty && protectedTerms.contains(fillerWordText) { continue }
            if isPairedAnswer(fillerWordText, wordRange: wordRange, in: ns) { continue }
            if isAmbiguousFiller(fillerWordText) {
                if ambiguousFillersAreFillers == nil {
                    ambiguousFillersAreFillers = !looksLikeOtherLanguage(text)
                }
                if ambiguousFillersAreFillers == false { continue }
            }
            removedCount += 1

            var range = match.range
            let replacement: String
            if match.range.location == 0 {
                removedAtStart = true
                replacement = ""
            } else {
                let nextChar: unichar? = match.range.upperBound < ns.length
                    ? ns.character(at: match.range.upperBound)
                    : nil
                if nextChar == nil
                    || nextChar == 0x0A || nextChar == 0x0D
                    || nextChar == 0x2E || nextChar == 0x21 || nextChar == 0x3F
                    || nextChar == 0x2C || nextChar == 0x3B || nextChar == 0x3A {
                    replacement = ""
                } else if match.range(at: 1).location != NSNotFound {
                    replacement = " "
                } else {
                    let prevChar = ns.character(at: match.range.location - 1)
                    replacement = prevChar == 0x20 || prevChar == 0x09 || prevChar == 0x0A || prevChar == 0x0D ? "" : " "
                }
            }
            // A filler said as its own sentence ("today. Um." or a take that's just "Uh.")
            // takes its end mark with it, so no "today.." is left.
            if replacement.isEmpty, startsSentence(at: match.range.location, in: ns) {
                range.length += sentenceEndRunLength(from: match.range.upperBound, in: ns)
            }
            guard let swiftRange = Range(range, in: output) else { continue }
            output.replaceSubrange(swiftRange, with: replacement)
        }
        if removedAtStart {
            output = replacingMatches(regex: leadingStrayDotRegex, in: output, limit: 1) { _ in "" }
        }
        return output
    }

    private static func isAmbiguousFiller(_ word: String) -> Bool {
        guard let ambiguousFillerRegex else { return false }
        let range = NSRange(word.startIndex..<word.endIndex, in: word)
        return ambiguousFillerRegex.firstMatch(in: word, range: range) != nil
    }

    /// True when the take, read without its fillers, is confidently a language other than
    /// English. English-looking takes never pay for the language read.
    static func looksLikeOtherLanguage(_ text: String) -> Bool {
        guard !DictationSpokenCleanupRules.looksEnglish(text) else { return false }
        let withoutFillers = replacingMatches(regex: anyFillerRegex, in: text) { _ in "" }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(withoutFillers)
        guard let top = recognizer.languageHypotheses(withMaximum: 1).max(by: { $0.value < $1.value }) else { return false }
        return top.key != .english && top.value >= otherLanguageConfidence
    }

    /// "uh huh", "uh oh" and "mm hmm" are answers, so neither half is a filler.
    private static func isPairedAnswer(_ word: String, wordRange: NSRange, in ns: NSString) -> Bool {
        let lowered = word.lowercased()
        if lowered.hasPrefix("uh") {
            return pairedAnswerSecondWords.contains(adjacentWord(after: wordRange.upperBound, in: ns))
        }
        if lowered.hasPrefix("h") {
            return pairedAnswerFirstWords.contains(adjacentWord(before: wordRange.location, in: ns))
        }
        return false
    }

    /// The lowercased word right after `index`, across spaces or tabs only.
    private static func adjacentWord(after index: Int, in ns: NSString) -> String {
        var position = index
        guard position < ns.length, ns.character(at: position) == 0x20 || ns.character(at: position) == 0x09 else { return "" }
        while position < ns.length, ns.character(at: position) == 0x20 || ns.character(at: position) == 0x09 { position += 1 }
        let start = position
        while position < ns.length, let scalar = UnicodeScalar(ns.character(at: position)),
              CharacterSet.letters.contains(scalar) { position += 1 }
        return ns.substring(with: NSRange(location: start, length: position - start)).lowercased()
    }

    /// The lowercased word right before `index`, across spaces or tabs only.
    private static func adjacentWord(before index: Int, in ns: NSString) -> String {
        var position = index
        guard position > 0, ns.character(at: position - 1) == 0x20 || ns.character(at: position - 1) == 0x09 else { return "" }
        while position > 0, ns.character(at: position - 1) == 0x20 || ns.character(at: position - 1) == 0x09 { position -= 1 }
        let end = position
        while position > 0, let scalar = UnicodeScalar(ns.character(at: position - 1)),
              CharacterSet.letters.contains(scalar) { position -= 1 }
        return ns.substring(with: NSRange(location: position, length: end - position)).lowercased()
    }

    /// True when only whitespace sits between `index` and the start of the text or a `.!?`.
    private static func startsSentence(at index: Int, in ns: NSString) -> Bool {
        var position = index
        while position > 0 {
            let character = ns.character(at: position - 1)
            if character == 0x20 || character == 0x09 || character == 0x0A || character == 0x0D {
                position -= 1
                continue
            }
            return character == 0x2E || character == 0x21 || character == 0x3F
        }
        return true
    }

    private static func sentenceEndRunLength(from index: Int, in ns: NSString) -> Int {
        var position = index
        while position < ns.length {
            let character = ns.character(at: position)
            guard character == 0x2E || character == 0x21 || character == 0x3F else { break }
            position += 1
        }
        return position - index
    }

    private static func removingLeadingOpenerIfSafe(
        from text: String,
        removedCount: inout Int,
        protectedTerms: Set<String>
    ) -> String {
        guard wordCount(in: text) >= 5 else { return text }
        return replacingMatches(regex: leadingOpenerRegex, in: text, limit: 1) { match in
            if !protectedTerms.isEmpty {
                let raw = matchText(match, in: text)
                let bare = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: openerTrimCharacters)
                if protectedTerms.contains(bare) {
                    return raw
                }
            }
            removedCount += 1
            return ""
        }
    }

    private static func collapsingDuplicateWords(in text: String, removedCount: inout Int) -> String {
        replacingMatches(regex: duplicateWordRegex, in: text) { match in
            guard let wordRange = Range(match.range(at: 1), in: text) else {
                return matchText(match, in: text)
            }
            let run = matchText(match, in: text)
            removedCount += run.split(whereSeparator: \.isWhitespace).count - 1
            // Keep the first word's case. Spacing is normalized by the next pass.
            return String(text[wordRange]) + " "
        }
    }

    private static func normalizeSpacing(in text: String) -> String {
        let withoutPunctuationSpaces = replacingMatches(regex: punctuationSpacingRegex, in: text) { match in
            guard match.numberOfRanges >= 2,
                  let punctuationRange = Range(match.range(at: 1), in: text) else {
                return matchText(match, in: text)
            }
            return String(text[punctuationRange])
        }

        let collapsedWhitespace = replacingMatches(regex: repeatedWhitespaceRegex, in: withoutPunctuationSpaces) { _ in
            " "
        }

        return collapsedWhitespace.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func addFinalPunctuationIfSafe(to text: String) -> String {
        guard shouldAddFinalPunctuation(to: text) else { return text }
        return text + "."
    }

    private static func shouldAddFinalPunctuation(to text: String) -> Bool {
        guard wordCount(in: text) >= 6 else { return false }
        guard text.rangeOfCharacter(from: protectedCharacters) == nil else { return false }
        guard !text.contains("\n") else { return false }
        guard let lastScalar = text.unicodeScalars.last else { return false }
        guard !sentenceEndCharacters.contains(lastScalar) else { return false }
        guard !trailingPauseCharacters.contains(lastScalar) else { return false }
        return true
    }

    private static func replacingMatches(
        regex: NSRegularExpression?,
        in text: String,
        limit: Int? = nil,
        replacement: (NSTextCheckingResult) -> String
    ) -> String {
        guard let regex else { return text }
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let selectedMatches: [NSTextCheckingResult]
        if limit == 1 {
            selectedMatches = regex.firstMatch(in: text, range: fullRange).map { [$0] } ?? []
        } else {
            selectedMatches = regex.matches(in: text, range: fullRange)
        }
        guard !selectedMatches.isEmpty else { return text }

        var result = text
        for match in selectedMatches.reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            result.replaceSubrange(range, with: replacement(match))
        }
        return result
    }

    private static func matchText(_ match: NSTextCheckingResult, in text: String) -> String {
        guard let range = Range(match.range, in: text) else { return "" }
        return String(text[range])
    }

    static func wordCount(in text: String) -> Int {
        text.split { !$0.isLetter && !$0.isNumber }.count
    }
}
