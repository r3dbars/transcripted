import Foundation

/// Constrained LCS merge guard ensuring smart cleanup can punctuate, fix casing,
/// collapse short fillers/restarts, and apply allowed normalizations without
/// hallucinating words, rewording meaning, or dropping whole clauses.
enum DictationSmartCleanupMergeGuard {
    enum FallbackReason: String, Sendable, Equatable {
        case emptyOutput
        case refusalOrChatter
        case excessiveDeletion
        case excessiveExpansion
        case inputTooLargeForAlignment
    }

    struct Stats: Sendable, Equatable {
        var blockedDeletions: Int = 0
        var blockedInsertions: Int = 0
        var blockedReplacements: Int = 0
        var allowedDeletions: Int = 0
        var allowedReplacements: Int = 0
        var intervened: Bool {
            blockedDeletions > 0 || blockedInsertions > 0 || blockedReplacements > 0
        }
    }

    struct Output: Sendable, Equatable {
        let text: String
        let usedAIOutput: Bool
        let fallbackReason: FallbackReason?
        let stats: Stats
    }

    private struct Token {
        let leadingWhitespace: String
        let raw: String
        let core: String
        let alphanumericCore: String
        let leadingPunctuation: String
        let trailingPunctuation: String
        var isWord: Bool { !alphanumericCore.isEmpty }
        var isStandaloneTypography: Bool { !isWord && (raw == "—" || raw == "–") }
        var isProtectedToken: Bool { isWord || !isStandaloneTypography }
    }

    private enum DiffOp {
        case equal(Range<Int>, Range<Int>)
        case delete(Range<Int>)
        case insert(Range<Int>)
        case replace(Range<Int>, Range<Int>)
    }

    private static let maxInputWords = 1200
    private static let maxCandidateWords = 1400
    private static let defaultMaxDeletionWords = 4
    private static let guidedMaxDeletionWords = 8
    private static let restartLookaheadWords = 10
    private static let refusalPrefixes = [
        "i cannot", "i can't", "i'm sorry", "as an ai",
        "here is the", "here's the", "sure, here", "certainly,",
    ]
    private static let selfCorrectionCues: Set<String> = [
        "actually", "wait", "sorry", "mean", "scratch", "never", "rather", "instead",
    ]
    private static let selfCorrectionLeadIns: Set<String> = ["no", "i", "oh", "or"]
    private static let selfCorrectionTailCues: Set<String> = [
        "actually", "wait", "sorry", "no", "mean", "never", "mind", "scratch",
    ]
    private static let selfCorrectionTailFollowers: Set<String> = ["that", "it"]
    private static let glueWords: Set<String> = [
        "the", "a", "an", "of", "to", "in", "on", "at", "for",
        "and", "or", "is", "it", "that", "this", "with", "be", "by", "as",
    ]
    /// Apostrophes are already stripped (`alphanumericCore`), so "don't" is "dont".
    private static let negationWords: Set<String> = [
        "not", "no", "never", "nor", "neither", "none", "nothing", "nobody", "nowhere", "without",
        "cannot", "cant", "dont", "doesnt", "didnt", "wont", "wouldnt", "shouldnt", "couldnt",
        "isnt", "arent", "wasnt", "werent", "havent", "hasnt", "hadnt", "aint", "mustnt", "neednt",
    ]
    private static let numberWords: Set<String> = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen",
        "nineteen", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety",
        "hundred", "thousand", "million", "billion",
    ]
    private static let outerSentencePunctuation: Set<Character> = [
        ",", ".", ";", ":", "!", "?", "(", ")", "\"", "'", "’", "“", "”", "‘", "[", "]", "{", "}", "—", "–",
    ]
    private static let allowedAlnumJoinCharacters: Set<Character> = ["'", "’", "-"]
    private static let safeTrailingPunctuation: Set<Character> = [".", "?", "!", ",", ";", ":"]
    private static let tidyPatterns: [(regex: NSRegularExpression, template: String)] = [
        (#"[ \t]{2,}"#, " "), (#"[ \t]+([,;:!?]|\.(?![\p{L}\p{N}]))"#, "$1"),
        (#"[ \t]+\n"#, "\n"), (#"\n[ \t]+"#, "\n"), (#"\n{3,}"#, "\n\n"),
    ].compactMap { p, t in (try? NSRegularExpression(pattern: p)).map { ($0, t) } }

    static func apply(
        input: String,
        candidate: String,
        customDictionaryTerms: Set<String> = []
    ) -> Output {
        let extracted = DictationSmartCleanupPrompt.extractCleanedText(from: candidate)
        guard !extracted.isEmpty else { return fallback(input: input, reason: .emptyOutput) }
        if hasUnexpectedRefusalOrChatter(candidate: extracted, input: input) {
            return fallback(input: input, reason: .refusalOrChatter)
        }

        let inTokens = tokenize(input)
        let candTokens = tokenize(extracted)
        let inWordCount = inTokens.filter(\.isWord).count
        let candWordCount = candTokens.filter(\.isWord).count

        if inWordCount > maxInputWords || candWordCount > maxCandidateWords
            || inTokens.count > maxInputWords + 200 || candTokens.count > maxCandidateWords + 200
        {
            return fallback(input: input, reason: .inputTooLargeForAlignment)
        }
        if inWordCount == 0 {
            return fallback(input: input, reason: candWordCount > 0 ? .excessiveExpansion : .emptyOutput)
        }
        let minRatio = inWordCount > 60 ? 0.75 : 0.70
        if candWordCount < Int(Double(inWordCount) * minRatio) {
            return fallback(input: input, reason: .excessiveDeletion)
        }
        if candWordCount > Int(Double(inWordCount) * 1.25) + 5 {
            return fallback(input: input, reason: .excessiveExpansion)
        }

        let normalizedTerms = Set(customDictionaryTerms.map(normalizePhraseForDictionary).filter { !$0.isEmpty })
        var emitted: [Token] = []
        emitted.reserveCapacity(max(inTokens.count, candTokens.count))
        var stats = Stats()

        for op in diffOpcodes(inTokens: inTokens, candTokens: candTokens) {
            switch op {
            case let .equal(_, candRange):
                emitted.append(contentsOf: candTokens[candRange])
            case let .insert(candRange):
                let slice = candTokens[candRange]
                if slice.contains(where: \.isProtectedToken) { stats.blockedInsertions += 1 }
                else { emitted.append(contentsOf: slice) }
            case let .delete(inRange):
                let slice = Array(inTokens[inRange])
                if slice.allSatisfy(\.isStandaloneTypography) { continue }
                let deletedWords = slice.filter(\.isWord)
                if !deletedWords.isEmpty,
                   !slice.contains(where: { !$0.isWord && $0.isProtectedToken }),
                   isAllowedDeletion(deletedWords: deletedWords, afterIndex: inRange.upperBound, in: inTokens)
                {
                    stats.allowedDeletions += 1
                } else {
                    emitted.append(contentsOf: slice)
                    stats.blockedDeletions += 1
                }
            case let .replace(inRange, candRange):
                let inSlice = Array(inTokens[inRange])
                let candSlice = Array(candTokens[candRange])
                if isAllowedReplacement(inSlice: inSlice, candSlice: candSlice, normalizedDictionaryTerms: normalizedTerms) {
                    emitted.append(contentsOf: candSlice)
                    stats.allowedReplacements += 1
                } else {
                    emitted.append(contentsOf: restoredTokens(inSlice: inSlice, candSlice: candSlice))
                    stats.blockedReplacements += 1
                }
            }
        }

        let merged = assembleAndTidy(tokens: emitted, candidateStartedUppercase: extracted.first(where: \.isLetter)?.isUppercase ?? false)
        guard !merged.isEmpty else { return fallback(input: input, reason: .emptyOutput) }
        return Output(text: merged, usedAIOutput: true, fallbackReason: nil, stats: stats)
    }

    private static func fallback(input: String, reason: FallbackReason) -> Output {
        Output(text: input, usedAIOutput: false, fallbackReason: reason, stats: Stats())
    }

    private static func hasUnexpectedRefusalOrChatter(candidate: String, input: String) -> Bool {
        let normCand = candidate.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "’", with: "'")
        let normIn = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "’", with: "'")
        let normInNoApostrophe = normIn.replacingOccurrences(of: "'", with: "")
        return refusalPrefixes.contains { prefix in
            guard matchesPrefix(normCand, prefix: prefix) else { return false }
            let prefixNoApostrophe = prefix.replacingOccurrences(of: "'", with: "")
            return !matchesPrefix(normIn, prefix: prefix) && !matchesPrefix(normInNoApostrophe, prefix: prefixNoApostrophe)
        }
    }

    private static func matchesPrefix(_ text: String, prefix: String) -> Bool {
        guard text.hasPrefix(prefix) else { return false }
        if prefix.last?.isLetter != true { return true }
        let endIndex = text.index(text.startIndex, offsetBy: prefix.count)
        return endIndex == text.endIndex || !text[endIndex].isLetter
    }

    private static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        var index = text.startIndex
        let end = text.endIndex
        while index < end {
            let wsStart = index
            while index < end && text[index].isWhitespace { index = text.index(after: index) }
            let leadingWS = String(text[wsStart..<index])
            guard index < end else { break }
            let rawStart = index
            while index < end && !text[index].isWhitespace { index = text.index(after: index) }
            tokens.append(makeToken(leadingWhitespace: leadingWS, raw: String(text[rawStart..<index])))
        }
        return tokens
    }

    private static func splitOuterSentencePunctuation(_ text: String) -> (leading: String, middle: String, trailing: String) {
        var start = text.startIndex
        let end = text.endIndex
        while start < end && outerSentencePunctuation.contains(text[start]) {
            if text[start] == "." {
                let prevIsDot = start > text.startIndex && text[text.index(before: start)] == "."
                let next = text.index(after: start)
                if !prevIsDot && next < end && (text[next].isLetter || text[next].isNumber) {
                    break
                }
            }
            start = text.index(after: start)
        }
        var stop = end
        while stop > start {
            let prev = text.index(before: stop)
            if !outerSentencePunctuation.contains(text[prev]) { break }
            stop = prev
        }
        return (String(text[text.startIndex..<start]), String(text[start..<stop]), String(text[stop..<end]))
    }

    private static func makeToken(leadingWhitespace: String, raw: String) -> Token {
        let parts = splitOuterSentencePunctuation(raw)
        let normalizedMiddle = parts.middle.lowercased().replacingOccurrences(of: "’", with: "'")
        let alnum = String(normalizedMiddle.filter { $0.isLetter || $0.isNumber })
        let core = alnum.isEmpty ? raw : normalizedMiddle
        return Token(
            leadingWhitespace: leadingWhitespace,
            raw: raw,
            core: core,
            alphanumericCore: alnum,
            leadingPunctuation: parts.leading,
            trailingPunctuation: parts.trailing
        )
    }

    private static func diffOpcodes(inTokens: [Token], candTokens: [Token]) -> [DiffOp] {
        let totalIn = inTokens.count
        let totalCand = candTokens.count

        // Strip only common suffix so restarts at the beginning align with the
        // speaker's final version (latest matching tokens in `inTokens`).
        var suffix = 0
        while suffix < totalIn && suffix < totalCand
            && inTokens[totalIn - 1 - suffix].core == candTokens[totalCand - 1 - suffix].core
        {
            suffix += 1
        }

        var matches: [(Int, Int)] = []
        matches.reserveCapacity(min(totalIn, totalCand))
        let midIn = totalIn - suffix
        let midCand = totalCand - suffix
        if midIn > 0 && midCand > 0 {
            let cols = midCand + 1
            var dp = [UInt16](repeating: 0, count: (midIn + 1) * cols)
            for i in stride(from: midIn - 1, through: 0, by: -1) {
                let inCore = inTokens[i].core
                let row = i * cols
                let nextRow = (i + 1) * cols
                for j in stride(from: midCand - 1, through: 0, by: -1) {
                    if inCore == candTokens[j].core {
                        dp[row + j] = dp[nextRow + j + 1] &+ 1
                    } else {
                        let down = dp[nextRow + j]
                        let right = dp[row + j + 1]
                        dp[row + j] = down >= right ? down : right
                    }
                }
            }
            var i = 0
            var j = 0
            while i < midIn && j < midCand {
                if dp[(i + 1) * cols + j] == dp[i * cols + j] {
                    i += 1
                } else if inTokens[i].core == candTokens[j].core {
                    matches.append((i, j))
                    i += 1
                    j += 1
                } else if dp[(i + 1) * cols + j] >= dp[i * cols + j + 1] {
                    i += 1
                } else {
                    j += 1
                }
            }
        }
        for s in 0..<suffix { matches.append((totalIn - suffix + s, totalCand - suffix + s)) }

        var ops: [DiffOp] = []
        var ai = 0
        var bj = 0
        for (mi, mj) in matches {
            appendMismatchOp(&ops, inRange: ai..<mi, candRange: bj..<mj)
            if case let .equal(prevIn, prevCand) = ops.last, prevIn.upperBound == mi && prevCand.upperBound == mj {
                ops[ops.count - 1] = .equal(prevIn.lowerBound..<(mi + 1), prevCand.lowerBound..<(mj + 1))
            } else {
                ops.append(.equal(mi..<(mi + 1), mj..<(mj + 1)))
            }
            ai = mi + 1
            bj = mj + 1
        }
        appendMismatchOp(&ops, inRange: ai..<totalIn, candRange: bj..<totalCand)
        return ops
    }

    private static func appendMismatchOp(_ ops: inout [DiffOp], inRange: Range<Int>, candRange: Range<Int>) {
        if !inRange.isEmpty && !candRange.isEmpty {
            ops.append(.replace(inRange, candRange))
        } else if !inRange.isEmpty {
            ops.append(.delete(inRange))
        } else if !candRange.isEmpty {
            ops.append(.insert(candRange))
        }
    }

    private static func isAllowedDeletion(deletedWords: [Token], afterIndex: Int, in tokens: [Token]) -> Bool {
        // A dropped "not" or number flips the meaning, so even a short span
        // that holds one needs the same evidence as a long one.
        let meaningWords = deletedWords.map(\.alphanumericCore).filter(isMeaningBearingWord)
        if deletedWords.count <= defaultMaxDeletionWords && meaningWords.isEmpty { return true }
        guard deletedWords.count <= guidedMaxDeletionWords else { return false }

        // A lone "no" is a cue word too, but on its own it's the negation itself.
        if (meaningWords.isEmpty || deletedWords.count > 1) && hasSelfCorrectionCueAtTail(of: deletedWords) {
            return true
        }

        let upcoming = tokens[afterIndex...].lazy.filter(\.isWord).prefix(restartLookaheadWords)
        let upcomingWords = Array(upcoming)
        // A lone "not" or number right before "actually", "mean" or "wait" is
        // usually part of the sentence ("did not mean to"), not an abandoned
        // phrase, so it only goes when the words after it say it again.
        let isLoneMeaningWord = !meaningWords.isEmpty && deletedWords.count == 1
        if !isLoneMeaningWord, let first = upcomingWords.first {
            if selfCorrectionCues.contains(first.alphanumericCore) { return true }
            if selfCorrectionLeadIns.contains(first.alphanumericCore),
               upcomingWords.count >= 2,
               selfCorrectionCues.contains(upcomingWords[1].alphanumericCore)
            {
                return true
            }
        }

        let lookaheadSet = Set(upcomingWords.map(\.alphanumericCore))
        // A restart may drop a negation or number only when it says it again.
        guard meaningWords.allSatisfy(lookaheadSet.contains) else { return false }
        if deletedWords.count <= defaultMaxDeletionWords { return true }

        let deletedContent = deletedWords.map(\.alphanumericCore).filter { !glueWords.contains($0) }
        guard !deletedContent.isEmpty else { return false }
        let repeatedCount = deletedContent.filter { lookaheadSet.contains($0) }.count
        return repeatedCount * 2 >= deletedContent.count
    }

    /// Negations and numbers: words whose loss changes what was said.
    private static func isMeaningBearingWord(_ alphanumericCore: String) -> Bool {
        alphanumericCore.contains(where: \.isNumber)
            || negationWords.contains(alphanumericCore)
            || numberWords.contains(alphanumericCore)
    }

    private static func hasSelfCorrectionCueAtTail(of deletedWords: [Token]) -> Bool {
        guard let last = deletedWords.last?.alphanumericCore else { return false }
        if selfCorrectionTailCues.contains(last) { return true }
        if deletedWords.count >= 2 {
            let prev = deletedWords[deletedWords.count - 2].alphanumericCore
            if selfCorrectionTailCues.contains(prev),
               selfCorrectionTailCues.contains(last) || selfCorrectionTailFollowers.contains(last)
            {
                return true
            }
        }
        return false
    }

    private static func isAllowedReplacement(
        inSlice: [Token],
        candSlice: [Token],
        normalizedDictionaryTerms: Set<String>
    ) -> Bool {
        let inJoined = inSlice.map(\.alphanumericCore).joined()
        let candJoined = candSlice.map(\.alphanumericCore).joined()
        let hasProtectedSymbols = inSlice.contains(where: hasProtectedNonAlnumCharacter)
            || candSlice.contains(where: hasProtectedNonAlnumCharacter)
        if !hasProtectedSymbols && !inJoined.isEmpty && inJoined == candJoined { return true }

        guard !normalizedDictionaryTerms.isEmpty else { return false }
        let inWords = inSlice.filter(\.isWord).count
        let candWords = candSlice.filter(\.isWord).count
        guard candWords > 0 && inWords <= max(4, candWords * 3) else { return false }
        let candPhrase = normalizePhraseForDictionary(candSlice.map(\.raw).joined(separator: " "))
        if normalizedDictionaryTerms.contains(candPhrase) { return true }
        if candPhrase.hasSuffix("'s") {
            let base = String(candPhrase.dropLast(2))
            if !base.isEmpty && normalizedDictionaryTerms.contains(base) { return true }
        }
        return false
    }

    private static func hasProtectedNonAlnumCharacter(in token: Token) -> Bool {
        token.core.contains { ch in
            !(ch.isLetter || ch.isNumber || allowedAlnumJoinCharacters.contains(ch))
        }
    }

    private static func normalizePhraseForDictionary(_ phrase: String) -> String {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        return splitOuterSentencePunctuation(trimmed).middle.lowercased().replacingOccurrences(of: "’", with: "'")
    }

    private static func restoredTokens(inSlice: [Token], candSlice: [Token]) -> [Token] {
        guard !inSlice.isEmpty else { return [] }
        var restored = inSlice

        if let firstCand = candSlice.first, let firstIn = restored.first {
            var newRaw = firstIn.raw
            if let candFirstChar = firstCand.raw.dropFirst(firstCand.leadingPunctuation.count).first,
               candFirstChar.isUppercase,
               firstIn.leadingPunctuation.isEmpty,
               shouldCapitalizeRestoredWord(firstIn.raw)
            {
                newRaw = firstIn.raw.prefix(1).uppercased() + firstIn.raw.dropFirst()
            }
            let ws = firstCand.leadingWhitespace.isEmpty ? firstIn.leadingWhitespace : firstCand.leadingWhitespace
            restored[0] = makeToken(leadingWhitespace: ws, raw: newRaw)
        }

        if let lastCand = candSlice.last,
           let lastIn = restored.last,
           lastIn.trailingPunctuation.isEmpty,
           !lastCand.trailingPunctuation.isEmpty
        {
            let safeSuffix = String(lastCand.trailingPunctuation.filter { safeTrailingPunctuation.contains($0) })
            if !safeSuffix.isEmpty {
                restored[restored.count - 1] = makeToken(leadingWhitespace: lastIn.leadingWhitespace, raw: lastIn.raw + safeSuffix)
            }
        }
        return restored
    }

    private static func shouldCapitalizeRestoredWord(_ raw: String) -> Bool {
        guard let first = raw.first, first.isLowercase else { return false }
        guard !raw.dropFirst().contains(where: \.isUppercase) else { return false }
        return !raw.contains("/") && !raw.contains("@") && !raw.contains(":") && !raw.contains(".") && !raw.contains("_")
    }

    private static func assembleAndTidy(tokens: [Token], candidateStartedUppercase: Bool) -> String {
        guard !tokens.isEmpty else { return "" }
        var pieces: [String] = []
        pieces.reserveCapacity(tokens.count * 2)
        for (index, token) in tokens.enumerated() {
            if index > 0 {
                let nlCount = token.leadingWhitespace.filter(\.isNewline).count
                pieces.append(nlCount >= 2 ? "\n\n" : (nlCount == 1 ? "\n" : " "))
            }
            pieces.append(token.raw)
        }
        var result = pieces.joined()
        for entry in tidyPatterns {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = entry.regex.stringByReplacingMatches(in: result, range: range, withTemplate: entry.template)
        }
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        if candidateStartedUppercase,
           let first = result.first, first.isLowercase,
           shouldCapitalizeRestoredWord(String(result.prefix(while: { !$0.isWhitespace })))
        {
            result = first.uppercased() + result.dropFirst()
        }
        return result
    }
}
