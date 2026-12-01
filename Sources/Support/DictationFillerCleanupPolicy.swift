import Foundation

struct DictationFillerCleanupResult: Equatable, Sendable {
    let text: String
    let removedCount: Int
    let changed: Bool
}

enum DictationFillerCleanupPolicy {
    private static let fillerWord = #"(?:[Uu]m+|[Uu]h+|[Aa]h+|[Ee]r+|[Ee]rm+|[Hh]m+|[Hh]mm+)"#
    /// Matches standalone spoken fillers ("um", "uh", etc.), including comma-wrapped ", um, " so
    /// no orphaned comma is left behind, while never swallowing sentence-ending `.!?` or `\n`.
    private static let fillerRegex = try? NSRegularExpression(
        pattern: #"(?:(,[ \t]+)|([ \t]+)(?=\#(fillerWord)(?![\p{L}\p{N}_])[,;:]*(?:-(?!\p{L}))*[ \t]*(?:[.!?\n\r]|$))|(?<!\S))(\#(fillerWord))(?![\p{L}\p{N}_])[,;:]*(?:-(?!\p{L}))*[ \t]*"#
    )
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

    static func clean(_ text: String, protectedTerms: Set<String> = []) -> DictationFillerCleanupResult {
        let original = text
        var working = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !working.isEmpty else {
            return DictationFillerCleanupResult(text: working, removedCount: 0, changed: false)
        }

        var removedCount = 0
        working = removingStandaloneFillers(from: working, removedCount: &removedCount, protectedTerms: protectedTerms)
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
        let ns = text as NSString
        var removedAtStart = false
        var output = replacingMatches(regex: fillerRegex, in: text) { match in
            let fillerWordText = match.numberOfRanges > 3 && match.range(at: 3).location != NSNotFound
                ? ns.substring(with: match.range(at: 3))
                : matchText(match, in: text)
            if !protectedTerms.isEmpty && protectedTerms.contains(fillerWordText) {
                return matchText(match, in: text)
            }
            removedCount += 1
            if match.range.location == 0 {
                removedAtStart = true
                return ""
            }
            let nextChar: unichar? = match.range.upperBound < ns.length
                ? ns.character(at: match.range.upperBound)
                : nil
            if nextChar == nil
                || nextChar == 0x0A || nextChar == 0x0D
                || nextChar == 0x2E || nextChar == 0x21 || nextChar == 0x3F
                || nextChar == 0x2C || nextChar == 0x3B || nextChar == 0x3A {
                return ""
            }
            let hasLeadingComma = match.numberOfRanges > 1 && match.range(at: 1).location != NSNotFound
            if hasLeadingComma {
                return " "
            }
            let prevChar = ns.character(at: match.range.location - 1)
            if prevChar == 0x20 || prevChar == 0x09 || prevChar == 0x0A || prevChar == 0x0D {
                return ""
            }
            return " "
        }
        if removedAtStart {
            output = replacingMatches(regex: leadingStrayDotRegex, in: output, limit: 1) { _ in "" }
        }
        return output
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
