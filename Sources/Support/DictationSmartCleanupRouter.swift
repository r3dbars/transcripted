import Foundation

/// Policy P5 router deciding whether a dictation take should be sent to local
/// smart cleanup or stay on deterministic spoken-cleanup rules alone.
enum DictationSmartCleanupRouter {
    enum Reason: String, Sendable, Equatable {
        case nonEnglish
        case tooShort
        case cleanShortTake
        case longTake
        case nearRepeat
        case unpunctuatedRun
    }

    struct Decision: Sendable, Equatable {
        let shouldUseAI: Bool
        let reason: Reason
        let wordCount: Int
        let maxUnpunctuatedRun: Int
    }

    private static let minimumWordCount = 8
    private static let longTakeWordThreshold = 40
    private static let unpunctuatedRunThreshold = 18
    private static let nearRepeatMinOffset = 2
    private static let nearRepeatMaxOffset = 7

    private static let glueWords: Set<String> = [
        "the", "a", "an", "of", "to", "in", "on", "at", "for",
        "and", "or", "is", "it", "that", "this", "with", "be", "by", "as",
    ]

    private static let runBreakCharacters: Set<Character> = [
        ".", ":", "?", "!", ",", ";", "—", "–",
    ]

    static func decide(for text: String) -> Decision {
        let analyzed = analyzeTokens(in: text)
        let words = analyzed.words
        let wordCount = words.count
        let maxRun = analyzed.maxUnpunctuatedRun

        guard DictationSpokenCleanupRules.looksEnglish(text) else {
            return Decision(
                shouldUseAI: false,
                reason: .nonEnglish,
                wordCount: wordCount,
                maxUnpunctuatedRun: maxRun
            )
        }

        guard wordCount >= minimumWordCount else {
            return Decision(
                shouldUseAI: false,
                reason: .tooShort,
                wordCount: wordCount,
                maxUnpunctuatedRun: maxRun
            )
        }

        if wordCount >= longTakeWordThreshold {
            return Decision(
                shouldUseAI: true,
                reason: .longTake,
                wordCount: wordCount,
                maxUnpunctuatedRun: maxRun
            )
        }

        if hasNearRepeat(in: words) {
            return Decision(
                shouldUseAI: true,
                reason: .nearRepeat,
                wordCount: wordCount,
                maxUnpunctuatedRun: maxRun
            )
        }

        if maxRun >= unpunctuatedRunThreshold {
            return Decision(
                shouldUseAI: true,
                reason: .unpunctuatedRun,
                wordCount: wordCount,
                maxUnpunctuatedRun: maxRun
            )
        }

        return Decision(
            shouldUseAI: false,
            reason: .cleanShortTake,
            wordCount: wordCount,
            maxUnpunctuatedRun: maxRun
        )
    }

    private static func analyzeTokens(in text: String) -> (words: [String], maxUnpunctuatedRun: Int) {
        var words: [String] = []
        var maxRun = 0
        var currentRun = 0
        var index = text.startIndex
        let end = text.endIndex

        while index < end {
            var sawNewline = false
            while index < end && text[index].isWhitespace {
                if text[index].isNewline { sawNewline = true }
                index = text.index(after: index)
            }
            if sawNewline { currentRun = 0 }
            guard index < end else { break }

            let tokenStart = index
            while index < end && !text[index].isWhitespace {
                index = text.index(after: index)
            }
            let raw = text[tokenStart..<index]
            let parts = splitOuterNonAlnum(raw)

            if parts.middle.isEmpty {
                if raw.contains(where: { runBreakCharacters.contains($0) }) {
                    currentRun = 0
                }
                continue
            }

            // Leading break punctuation (excluding a single leading `.` for dotfiles/decimals like `.env` or `.5`)
            if hasLeadingRunBreak(parts.leading) {
                currentRun = 0
            }

            let normalized = parts.middle.lowercased().replacingOccurrences(of: "’", with: "'")
            words.append(normalized)
            currentRun += 1
            if currentRun > maxRun {
                maxRun = currentRun
            }

            if parts.trailing.contains(where: { runBreakCharacters.contains($0) }) {
                currentRun = 0
            }
        }

        return (words, maxRun)
    }

    private static func splitOuterNonAlnum(_ raw: Substring) -> (leading: Substring, middle: Substring, trailing: Substring) {
        var start = raw.startIndex
        let end = raw.endIndex
        while start < end && !(raw[start].isLetter || raw[start].isNumber) {
            start = raw.index(after: start)
        }
        var stop = end
        while stop > start {
            let prev = raw.index(before: stop)
            if raw[prev].isLetter || raw[prev].isNumber { break }
            stop = prev
        }
        return (raw[raw.startIndex..<start], raw[start..<stop], raw[stop..<end])
    }

    private static func hasLeadingRunBreak(_ leading: Substring) -> Bool {
        guard !leading.isEmpty else { return false }
        if leading == "." { return false }
        return leading.contains(where: { runBreakCharacters.contains($0) })
    }

    private static func hasNearRepeat(in words: [String]) -> Bool {
        guard words.count >= 4 else { return false }
        let lastStart = words.count - 2
        for index in 0..<lastStart {
            let first = words[index]
            let second = words[index + 1]
            if glueWords.contains(first) && glueWords.contains(second) {
                continue
            }
            let maxOffset = min(nearRepeatMaxOffset, lastStart - index)
            guard maxOffset >= nearRepeatMinOffset else { continue }
            for offset in nearRepeatMinOffset...maxOffset {
                let candidate = index + offset
                if words[candidate] == first && words[candidate + 1] == second {
                    return true
                }
            }
        }
        return false
    }
}
