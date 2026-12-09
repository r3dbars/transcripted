import Foundation

/// Fixed spoken-English cleanup rules that run after the basic filler pass:
/// filler "like" / "you know", cut-off word starts, repeated phrases, spoken
/// version numbers, common compound words and product casing, a few commas and
/// question marks, and sentence capitals. Every rule is a regular expression
/// plus a short list of grammar words. No model and nothing learned at runtime.
///
/// The rules only run on text that reads as English (except sentence-start
/// capitalization, which also fixes short takes after leading-opener removal),
/// and only touch whole words that end at whitespace (optionally after
/// punctuation), so URLs, host names, file names and paths pass through unchanged.
enum DictationSpokenCleanupRules {
    struct Output: Equatable, Sendable {
        let text: String
        let removedCount: Int
    }

    static func apply(to text: String, protectedTerms: Set<String> = []) -> Output {
        guard looksEnglish(text) else {
            let capitalized = sentenceCapitals(in: text, protectedTerms: protectedTerms)
            return Output(text: capitalized, removedCount: 0)
        }
        var working = text
        var removed = 0
        working = removeFragments(in: working, removed: &removed, protectedTerms: protectedTerms)
        working = collapseRepeats(in: working, removed: &removed, protectedTerms: protectedTerms)

        let removedBeforeFillers = removed
        working = replace(likeRegex, in: working, removed: &removed) { match, removedHere in
            guard !shouldKeepLike(match, protectedTerms: protectedTerms) else { return match.group(0) }
            removedHere += 1
            return match.group(0).hasPrefix(",") ? " " : ""
        }
        working = replace(youKnowRegex, in: working, removed: &removed) { match, removedHere in
            guard !shouldKeepYouKnow(match, protectedTerms: protectedTerms) else { return match.group(0) }
            removedHere += 2
            return match.group(0).hasPrefix(",") ? " " : ""
        }
        working = replace(youKnowAtEndRegex, in: working, removed: &removed) { match, removedHere in
            guard !matchesProtectedTerm(match.group(0), protectedTerms: protectedTerms) else { return match.group(0) }
            removedHere += 2
            return match.group(1)
        }
        if removed > removedBeforeFillers {
            working = substitute(repeatedSpaceRegex, in: working, with: " ")
        }
        working = replace(hedgeRegex, in: working, removed: &removed) { match, removedHere in
            guard !matchesProtectedTerm(match.group(0), protectedTerms: protectedTerms) else { return match.group(0) }
            removedHere += 1
            return ""
        }
        if removed > removedBeforeFillers {
            working = substitute(repeatedSpaceRegex, in: working, with: " ")
            working = removeFragments(in: working, removed: &removed, protectedTerms: protectedTerms)
            working = collapseRepeats(in: working, removed: &removed, protectedTerms: protectedTerms)
        }

        working = replaceMatches(versionRegex, in: working) { match in
            spokenVersionReplacement(for: match, protectedTerms: protectedTerms)
        }
        let beforeLexicon = working
        working = replaceMatches(compoundRegex, in: working) { match in
            let matched = match.group(0)
            guard !protectedTerms.contains(matched) else { return matched }
            // "drop down" is also a verb ("we should drop down to the cheaper
            // plan"); it stays two words where it reads as one.
            if matched == "drop down", isVerbDropDown(match) {
                return matched
            }
            return compounds[matched] ?? matched
        }
        working = replaceMatches(brandRegex, in: working) { match in
            let matched = match.group(0)
            guard !protectedTerms.contains(matched) else { return matched }
            return brands[matched] ?? matched
        }
        if working != beforeLexicon {
            working = collapseRepeats(in: working, removed: &removed, protectedTerms: protectedTerms)
        }
        working = replaceMatches(pronounContractionRegex, in: working) { match in
            let token = match.tokenAtMatch()
            guard !protectedTerms.contains(token) else { return match.group(0) }
            return "I"
        }

        let currentWordCount = DictationFillerCleanupPolicy.wordCount(in: working)
        working = replaceMatches(openerCommaRegex, in: working) { match in
            guard !shouldSkipOpenerComma(match, wordCount: currentWordCount) else { return match.group(0) }
            return match.group(1) + ","
        }
        working = replaceMatches(softOpenerCommaRegex, in: working) { match in
            guard !shouldSkipSoftOpenerComma(match, wordCount: currentWordCount) else { return match.group(0) }
            return match.group(1) + ","
        }
        working = substitute(trailingPleaseCommaRegex, in: working, with: ",")
        working = commaBeforeBut(in: working)
        working = tidy(working)
        working = questionMarks(in: working)
        working = sentenceCapitals(in: working, protectedTerms: protectedTerms)
        return Output(text: working, removedCount: removed)
    }

    /// Exposed so `DictationFillerCleanupPolicy` can capitalize a sentence start if a
    /// post-cleanup leading-opener strip leaves a lowercase initial word.
    static func capitalizeSentenceStarts(in text: String, protectedTerms: Set<String> = []) -> String {
        sentenceCapitals(in: text, protectedTerms: protectedTerms)
    }

    // MARK: - Language gate

    /// Two distinct English marker words (or two occurrences of uniquely-English "the" in short
    /// imperatives like "Fix the bug in the build") making up at least an eighth of the words,
    /// OR six distinct English markers for long noun-heavy English dictations.
    static func looksEnglish(_ text: String) -> Bool {
        let words = text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: { !($0.isLetter || $0 == "'") })
        guard !words.isEmpty else { return false }
        var distinctMarkers: Set<Substring> = []
        var markerOccurrences = 0
        var theCount = 0
        for word in words where englishMarkers.contains(String(word)) {
            distinctMarkers.insert(word)
            markerOccurrences += 1
            if word == "the" { theCount += 1 }
        }
        return distinctMarkers.count >= 6
            || ((distinctMarkers.count >= 2 || theCount >= 2) && markerOccurrences * 8 >= words.count)
    }

    private static func isVerbDropDown(_ match: Match) -> Bool {
        let previous = match.previousWord()
        if dropDownNounBefore.contains(previous) { return false }
        return dropDownVerbBefore.contains(previous) || dropDownVerbAfter.contains(match.nextWord())
    }

    // MARK: - Steps

    private static func removeFragments(
        in text: String,
        removed: inout Int,
        protectedTerms: Set<String>
    ) -> String {
        replace(fragmentRegex, in: text, removed: &removed) { match, removedHere in
            guard !shouldKeepFragment(match, protectedTerms: protectedTerms) else { return match.group(0) }
            removedHere += 1
            return ""
        }
    }

    private static func collapseRepeats(
        in text: String,
        removed: inout Int,
        protectedTerms: Set<String>
    ) -> String {
        var working = text
        for _ in 0..<2 {
            let beforePass = removed
            for repeats in [repeatRegex, repeatedWordRegex] {
                working = replace(repeats, in: working, removed: &removed) { match, removedHere in
                    let rawPhrase = match.group(1)
                    if !protectedTerms.isEmpty {
                        let doubled = "\(rawPhrase) \(rawPhrase)"
                        if protectedTerms.contains(rawPhrase) || protectedTerms.contains(doubled) {
                            return match.group(0)
                        }
                    }
                    // Said three times or more is emphasis ("way way way"), and so is a protected word in a
                    // phrase ("no no no no"); a regex can't see either, so check the words around the match.
                    let phrase = rawPhrase.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
                    guard !phrase.allSatisfy(intentionalRepeatWords.contains) else { return match.group(0) }
                    guard !match.isInsideLongerRun(wordCount: phrase.count) else { return match.group(0) }
                    removedHere += phrase.count
                    return ""
                }
            }
            if removed == beforePass { break }
        }
        return working
    }

    private static func shouldKeepFragment(_ match: Match, protectedTerms: Set<String>) -> Bool {
        let fragment = match.group(1)
        if !protectedTerms.isEmpty {
            if protectedTerms.contains(fragment) || match.startsWithProtectedTerm(protectedTerms) {
                return true
            }
        }
        guard fragment.count == 1 else { return false }
        let prev = match.previousWord()
        if singleLetterKeepBefore.contains(prev) { return true }
        if mathVariableLetters.contains(fragment) {
            let next = match.nextWord()
            if next.count >= 3 && next.hasSuffix("s") && !next.hasSuffix("ss") {
                return true
            }
        }
        return false
    }

    private static func shouldKeepLike(_ match: Match, protectedTerms: Set<String>) -> Bool {
        let matched = match.group(0)
        if matchesProtectedTerm(matched, protectedTerms: protectedTerms) { return true }
        let hasComma = matched.contains(",")
        if match.isAtSentenceStart() && !hasComma { return true }
        if !hasComma {
            let prev = match.previousWord()
            if prev == "to" {
                let next = match.nextWord()
                if toLikeKeepAfter.contains(next) || isGerund(next) { return true }
            } else if prev == "it's" {
                let next = match.nextWord()
                if itsLikeKeepAfter.contains(next) || isGerund(next) { return true }
            }
        }
        return false
    }

    private static func shouldKeepYouKnow(_ match: Match, protectedTerms: Set<String>) -> Bool {
        let matched = match.group(0)
        if matchesProtectedTerm(matched, protectedTerms: protectedTerms) { return true }
        if match.isAtSentenceStart() && !matched.contains(",") { return true }
        return false
    }

    private static func isGerund(_ word: String) -> Bool {
        word.count >= 5 && word.hasSuffix("ing") && !nonGerundIngWords.contains(word)
    }

    private static func shouldSkipOpenerComma(_ match: Match, wordCount: Int) -> Bool {
        let opener = match.group(1).lowercased()
        if (opener == "okay" || opener == "alright") && match.result.range.location == 0 && wordCount >= 5 {
            return true
        }
        if opener == "hey" {
            let rawNext = match.nextWordRaw()
            let lowerNext = rawNext.lowercased()
            if heyKeepBefore.contains(lowerNext) { return true }
            if let first = rawNext.first, first.isUppercase, !isFirstPersonPronoun(rawNext) {
                return true
            }
        } else if opener == "oh" {
            if ohKeepBefore.contains(match.nextWord()) { return true }
        }
        return false
    }

    private static func shouldSkipSoftOpenerComma(_ match: Match, wordCount: Int) -> Bool {
        let opener = match.group(1).lowercased()
        if opener == "well" && match.result.range.location == 0 && wordCount >= 5 {
            return true
        }
        if opener == "no" {
            let nextTwo = match.nextWords(count: 2)
            if nextTwo == ["can", "do"] { return true }
        }
        return false
    }

    private static func isFirstPersonPronoun(_ token: String) -> Bool {
        let normalized = token.replacingOccurrences(of: "’", with: "'")
        return normalized == "I" || normalized == "I'm" || normalized == "I'd"
            || normalized == "I'll" || normalized == "I've"
    }

    private static func commaBeforeBut(in text: String) -> String {
        replaceMatches(sentenceRegex, in: text) { sentenceMatch in
            let sentence = sentenceMatch.group(0)
            return replaceMatches(midSentenceButRegex, in: sentence) { butMatch in
                let prefix = butMatch.ns.substring(to: butMatch.result.range.location)
                let prefixWords = prefix.split(whereSeparator: \.isWhitespace)
                guard prefixWords.count >= 4 else { return butMatch.group(0) }
                let prevWord = String(prefixWords.last ?? "")
                    .lowercased()
                    .trimmingCharacters(in: edgePunctuationCharacters)
                guard !butNoCommaBefore.contains(prevWord) else { return butMatch.group(0) }

                let suffix = butMatch.ns.substring(from: butMatch.result.range.upperBound)
                let suffixWords = suffix.split(whereSeparator: \.isWhitespace)
                // Require at least 2 words after "but" (so "but faster." stays untouched).
                guard suffixWords.count >= 3 else { return butMatch.group(0) }
                let wordAfterBut = String(suffixWords[1])
                    .lowercased()
                    .trimmingCharacters(in: edgePunctuationCharacters)
                guard wordAfterBut != "also" else { return butMatch.group(0) }
                return ", "
            }
        }
    }

    private static func tidy(_ text: String) -> String {
        var working = text
        working = substitute(doubleCommaRegex, in: working, with: ",")
        working = substitute(commaBeforeStopRegex, in: working, with: "")
        working = substitute(spaceBeforePunctuationRegex, in: working, with: "")
        working = substitute(spaceBeforeNewlineRegex, in: working, with: "")
        working = substitute(repeatedSpaceRegex, in: working, with: " ")
        working = substitute(leadingCommaRegex, in: working, with: "")
        return working.trimmingCharacters(in: .whitespaces)
    }

    /// Turns a closing period into a question mark on short sentences that open like a question
    /// ("can you…", "is this…", "what do…"). Long run-ons are left alone; they drift too often.
    private static func questionMarks(in text: String) -> String {
        replaceMatches(sentenceRegex, in: text) { match in
            let sentence = match.group(0)
            let body = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
            let isLast = match.result.range.upperBound == match.ns.length
            if isLast, let last = body.last, last.isLetter || last.isNumber {
                // A short last sentence with no closing mark: add the question mark when it reads as one,
                // unless the final token is a URL, file path, handle, or code-like identifier.
                if let lastToken = body.split(whereSeparator: \.isWhitespace).last,
                   isCodeLikeToken(String(lastToken)) {
                    return sentence
                }
                return isQuestion(body) ? sentence.replacingOccurrences(of: body, with: body + "?") : sentence
            }
            guard body.hasSuffix(".") && !body.hasSuffix("..") else { return sentence }
            if let abbrRegex = abbreviationEndRegex {
                let bodyRange = NSRange(body.startIndex..<body.endIndex, in: body)
                if abbrRegex.firstMatch(in: body, range: bodyRange) != nil {
                    return sentence
                }
            }
            guard isQuestion(String(body.dropLast())) else { return sentence }
            guard let dot = sentence.lastIndex(of: ".") else { return sentence }
            var output = sentence
            output.replaceSubrange(dot...dot, with: "?")
            return output
        }
    }

    private static func isQuestion(_ sentence: String) -> Bool {
        var words = sentence.split(whereSeparator: \.isWhitespace).map(String.init)
        // A name or greeting before a comma ("Sam, can you…") doesn't change the question.
        if let first = words.first, first.hasSuffix(","), words.count > 2 { words.removeFirst() }
        var rawRemaining = words
        var lowered = words.map {
            $0.lowercased()
                .replacingOccurrences(of: "’", with: "'")
                .trimmingCharacters(in: questionTrimCharacters)
        }
        while lowered.count > 1, leadingDiscourseWords.contains(lowered[0]) {
            lowered.removeFirst()
            rawRemaining.removeFirst()
        }
        guard (2...25).contains(lowered.count) else { return false }
        let joined = lowered.joined(separator: " ")
        guard !joined.hasPrefix("why don't") else { return false }
        let range = NSRange(joined.startIndex..<joined.endIndex, in: joined)
        guard questionStarts.contains(where: { $0.firstMatch(in: joined, range: range) != nil }) else { return false }
        guard !nonQuestionStatements.contains(where: { $0.firstMatch(in: joined, range: range) != nil }) else {
            return false
        }
        if let condRegex = invertedConditionalWithCommaRegex {
            let rawLowered = rawRemaining.joined(separator: " ")
                .lowercased()
                .replacingOccurrences(of: "’", with: "'")
            let rawRange = NSRange(rawLowered.startIndex..<rawLowered.endIndex, in: rawLowered)
            if condRegex.firstMatch(in: rawLowered, range: rawRange) != nil {
                return false
            }
        }
        return true
    }

    private static func isCodeLikeToken(_ token: String) -> Bool {
        token.rangeOfCharacter(from: codeLikeCharacters) != nil
            || token.dropLast().contains(".")
    }

    /// Capitalizes the first word of each sentence, except words that are cased on purpose
    /// (iPhone, macOS), words after an abbreviation ("i.e. the"), custom-dictionary terms,
    /// and anything that looks like a URL, path, handle or file name.
    private static func sentenceCapitals(in text: String, protectedTerms: Set<String> = []) -> String {
        replaceMatches(sentenceStartRegex, in: text) { match in
            let first = match.group(1), rest = match.group(2)
            let token = first + rest
            // Leave a bare single-letter "i" (e.g. collapsed "i I i I" -> "i") alone.
            if token == "i" && match.result.range.location == 0 && match.result.range.upperBound == match.ns.length {
                return match.group(0)
            }
            if !protectedTerms.isEmpty {
                let bareToken = token.trimmingCharacters(in: edgePunctuationCharacters)
                if protectedTerms.contains(token)
                    || protectedTerms.contains(bareToken)
                    || match.startsWithProtectedTerm(protectedTerms) {
                    return match.group(0)
                }
            }
            let casedOnPurpose = rest.contains(where: \.isUppercase)
            guard !casedOnPurpose && !isCodeLikeToken(token) else { return match.group(0) }
            return first.uppercased() + rest
        }
    }

    private static func spokenVersionReplacement(for match: Match, protectedTerms: Set<String>) -> String {
        let phrase = match.group(0)
        if !protectedTerms.isEmpty && protectedTerms.contains(phrase) { return phrase }

        let prevWord = match.previousWord()
        let nextWord = match.nextWord()

        guard let sepRegex = versionSeparatorRegex else { return phrase }
        let phraseRange = NSRange(phrase.startIndex..<phrase.endIndex, in: phrase)
        let sepMatches = sepRegex.matches(in: phrase, range: phraseRange)
        guard !sepMatches.isEmpty else { return phrase }

        let nsPhrase = phrase as NSString
        var rawParts: [String] = []
        var usesPoint = false
        var cursor = 0
        for sep in sepMatches {
            rawParts.append(nsPhrase.substring(with: NSRange(location: cursor, length: sep.range.location - cursor)))
            let sepText = nsPhrase.substring(with: sep.range).lowercased()
            if sepText.contains("point") { usesPoint = true }
            cursor = sep.range.upperBound
        }
        rawParts.append(nsPhrase.substring(from: cursor))

        // "At one point two people asked about it." is prose, never a version.
        if usesPoint && prevWord == "at" && rawParts.first?.lowercased() == "one" {
            return phrase
        }

        var trailingSuffix = ""
        if var lastTokens = rawParts.last?.split(separator: " ").map(String.init), lastTokens.count == 2 {
            let firstOfLast = lastTokens[0].lowercased()
            let secondOfLast = lastTokens[1]
            let isFirstSingleDigit = singleDigitTokens.contains(firstOfLast)
            let isMultiDot = sepMatches.count >= 2
            let shouldPeelTrailingDigit = !isFirstSingleDigit
                || (!isMultiDot && versionTrailingCountNouns.contains(nextWord))
            if shouldPeelTrailingDigit {
                lastTokens.removeLast()
                rawParts[rawParts.count - 1] = lastTokens.joined(separator: " ")
                trailingSuffix = " " + secondOfLast
            }
        }

        // Don't convert single-separator measurements/counts ("one dot two inches", "one point two times")
        // unless preceded by a version/product keyword ("version one dot zero").
        if sepMatches.count == 1
            && trailingSuffix.isEmpty
            && !versionPrefixes.contains(prevWord)
            && versionTrailingCountNouns.contains(nextWord) {
            return phrase
        }

        let digits = rawParts.map { part in
            part.lowercased()
                .split(separator: " ")
                .map { numberWords[String($0)] ?? String($0) }
                .joined()
        }
        return digits.joined(separator: ".") + trailingSuffix
    }

    private static func matchesProtectedTerm(_ matched: String, protectedTerms: Set<String>) -> Bool {
        guard !protectedTerms.isEmpty else { return false }
        let trimmed = matched.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: edgePunctuationCharacters)
        return !trimmed.isEmpty && protectedTerms.contains(trimmed)
    }
}
