import Foundation

/// Removes the call's own audio, heard back through the Mac's speakers, from
/// mic lines.
///
/// On laptop speakers (no headphones) the mic hears the other people too, so
/// their words came out twice: once from system audio and again on the mic as
/// "You" (or as extra local speakers in split mode). Apple voice processing
/// can't fix it here: it's off by default and stays off while a call app is
/// open, which is every call. So after both tracks are transcribed, the echoed
/// words are cut from each mic line, and the local user's own words stay.
///
/// A run of mic words is echo when:
/// - its word pairs also appear in a system line around the same time, in the
///   same order and close together there (gaps of up to `garbleGapWords` unmatched words inside a run
///   are speech-to-text garbling the echo, and go too);
/// - it has at least `minimumLongRunWords` words, or `minimumRunWords` in a
///   mic line that mostly matches the call (`minimumMatchedShare`): a few
///   matching words inside a longer local sentence ("Wait, the billing page
///   is blocked") are the local user quoting, and stay;
/// - a mic line with a negation the call around it didn't say ("We cannot
///   ship…" over "We can ship…") is left whole;
/// - its estimated time lies mostly inside that system speech (allowing
///   `echoDelay` for the sound to reach the mic). An echo happens while the
///   other person talks; a reply that repeats their words ("Tuesday at three
///   works") comes after, and is kept;
/// - the mic audibly heard the call line it matched: its loudness followed
///   the call's through that turn (`callReachedMic`). With headphones it
///   doesn't, so two people saying the same words at once are both kept;
/// - the mic didn't lead: when the call plays the local user's own voice back,
///   the mic is the original and the system copy comes later. The host passes
///   that check as `micLeadsCall`; when it says so, the run stays.
///
/// An added or swapped negation or number ("we should NOT do it", "send FIFTY
/// units") keeps the phrase next to it, so a saved line never says the
/// opposite of, or a different amount from, what the local user said.
///
/// Words cut without a match of their own (a garbled gap, a wedge, a stub)
/// must look like a word of the call line they echo ("case" for "cases");
/// anything else ("Wait", "Never") is the local user, and stays.
///
/// Up to `wedgedGarbleWords` words left between two cut runs go too when they
/// also sit inside the call's speech, and so does a leftover of under two
/// words said inside it: that's garbled echo, not something the local user
/// said. A trimmed
/// line gets the estimated times of the words that stay.
///
/// Measured with the real pipeline (Parakeet, Nemotron) on a three-minute
/// meeting played through MacBook Pro speakers, with a second voice taking
/// turns on the mic: duplicated words 265 → 29 at 75% volume and 16 → 19 at
/// 45%, where it doesn't help (split mode 261 → 16 and 34 → 20). With no echo (the same voice, no
/// speakers) every transcript came out word for word the same. What's left
/// is echo the rules above couldn't tell apart from the local user (short
/// matches, a negation beside an echoed phrase, too little call speech for
/// the loudness proof); when in doubt, the local user's words are kept. When both sides talk over each other
/// nonstop the mic follows the local voice, not the call, so most of the
/// echo there is kept too.
///
/// Pure and dependency-free. Text never leaves this type; callers log counts.
enum MicSpeakerEchoFilter {
    struct Line: Equatable, Sendable {
        let start: Double
        let end: Double
        let text: String
        /// The call-side speaker, when known. Back-to-back system lines from
        /// one speaker are matched as one passage, since the diarizer can
        /// split a sentence ("Thursday at" / "noon").
        var speaker: Int? = nil
    }

    /// System lines from one speaker this close together are one passage.
    static let passageJoinGap: Double = 0.5

    enum Outcome: Equatable, Sendable {
        case unchanged
        /// Echoed words cut out. `start`/`end` estimate where the kept words
        /// were said; `removed` are the cut words' estimated time spans.
        case trimmed(text: String, start: Double, end: Double, removed: [ClosedRange<Double>])
        /// The whole line was echo.
        case dropped
    }

    static let minimumRunWords = 3
    static let garbleGapWords = 2
    static let wedgedGarbleWords = 4
    /// How far apart in time a mic line and a system line may be and still
    /// be compared. Only for finding candidates, never for the overlap test.
    static let timeSlack: Double = 0.5
    /// How late the call can reach the mic through the speakers.
    static let echoDelay: Double = 0.25
    /// Word times inside a mic line are estimated from character position, so
    /// "near" grows with the line: 10% of its length either side.
    static let nearbyFractionOfLine = 0.1
    static let minimumTimeInsideSystemSpeech = 0.5
    static let minimumKeptWords = 2
    /// A matched run this long is cut wherever it sits in a mic line.
    static let minimumLongRunWords = 5
    /// A shorter matched run (3-4 words) is cut only when at least this much
    /// of its mic line's letters match the call.
    static let minimumMatchedShare = 0.65
    /// Timing a kept reply after the echo it followed must leave it this long.
    static let minimumKeptDuration = 0.3
    /// A whole mic line this short can still be echo when every word matches.
    static let minimumWholeLineWords = 2


    static func outcomes(
        mic: [Line],
        system: [Line],
        callReachedMic: (ClosedRange<Double>) -> Bool = { _ in true },
        micLeadsCall: (ClosedRange<Double>) -> Bool = { _ in false }
    ) -> [Outcome] {
        let systemLines = system
            .filter { $0.start.isFinite && $0.end.isFinite && $0.end > $0.start }
            .sorted { $0.start < $1.start }
        guard !systemLines.isEmpty, !mic.isEmpty else { return mic.map { _ in .unchanged } }
        // Every system word pair with its position in the whole call
        // transcript (so a run can be checked for order) and its estimated
        // time inside its line (so a phrase said early in a long turn doesn't
        // match the mic saying it again later).
        var positionsByPair: [String: [PairPosition]] = [:]
        var position = 0
        // One passage per system line, except same-speaker fragments joined
        // below. A chain never crosses passages, so "we should" from one
        // person and "should go" from the next never make "we should go".
        var passage = 0
        for (lineIndex, line) in systemLines.enumerated() {
            let tokens = wordTokens(in: line.text)
            let characters = Double(max(line.text.count, 1))
            for i in tokens.indices.dropLast() {
                let offset = Double(line.text.distance(from: line.text.startIndex, to: tokens[i].range.lowerBound))
                let time = line.start + (line.end - line.start) * offset / characters
                positionsByPair[tokens[i].word + " " + tokens[i + 1].word, default: []]
                    .append(PairPosition(line: lineIndex, passage: passage, position: position + i, time: time))
            }
            // Join a same-speaker fragment to the next one: index the pair
            // across the boundary and keep positions continuous.
            if lineIndex + 1 < systemLines.count,
               let speaker = line.speaker, systemLines[lineIndex + 1].speaker == speaker,
               systemLines[lineIndex + 1].start - line.end < passageJoinGap,
               let last = tokens.last, let first = wordTokens(in: systemLines[lineIndex + 1].text).first {
                positionsByPair[last.word + " " + first.word, default: []]
                    .append(PairPosition(line: lineIndex, passage: passage, position: position + tokens.count - 1, time: line.end))
                position += tokens.count
            } else {
                position += tokens.count + 1
                passage += 1
            }
        }
        let systemWords = systemLines.map { Set(words(in: $0.text)) }
        return mic.map {
            outcome(
                for: $0, systemLines: systemLines, systemWords: systemWords, positionsByPair: positionsByPair,
                callReachedMic: callReachedMic, micLeadsCall: micLeadsCall
            )
        }
    }

    private struct PairPosition {
        let line: Int
        let passage: Int
        let position: Int
        let time: Double
    }

    private static func outcome(
        for line: Line,
        systemLines: [Line],
        systemWords: [Set<String>],
        positionsByPair: [String: [PairPosition]],
        callReachedMic: (ClosedRange<Double>) -> Bool,
        micLeadsCall: (ClosedRange<Double>) -> Bool
    ) -> Outcome {
        let tokens = wordTokens(in: line.text)
        guard tokens.count >= minimumWholeLineWords, line.start.isFinite, line.end.isFinite else { return .unchanged }
        var overlapping: [Int] = []
        for (index, systemLine) in systemLines.enumerated() {
            if systemLine.start - timeSlack > line.end { break }
            if systemLine.end + timeSlack >= line.start { overlapping.append(index) }
        }
        guard !overlapping.isEmpty else { return .unchanged }
        let overlappingSet = Set(overlapping)
        let nearbyCallWords = overlapping.reduce(into: Set<String>()) { $0.formUnion(systemWords[$1]) }

        // Estimate each word's time from its character position.
        let text = line.text
        let duration = max(line.end - line.start, 0)
        let totalCharacters = Double(max(text.count, 1))
        var characterOffsets = tokens.map { Double(text.distance(from: text.startIndex, to: $0.range.lowerBound)) }
        characterOffsets.append(totalCharacters)
        func time(atToken index: Int) -> Double {
            line.start + duration * characterOffsets[index] / totalCharacters
        }
        func span(fromToken first: Int, to end: Int) -> ClosedRange<Double> {
            time(atToken: first)...max(time(atToken: first), time(atToken: end))
        }

        // Match word pairs against call lines near the pair's own estimated
        // time (so in a long mic line a common phrase can't match something
        // said minutes away), in the call's order and close together there:
        // each match must come a little after the previous one, or it starts
        // a new chain. Runs never span chains, so "ship Friday, not Monday"
        // can't match "not Monday, ship Friday".
        let window = timeSlack + nearbyFractionOfLine * duration
        var chainOfToken = [Int?](repeating: nil, count: tokens.count)
        var linesOfChain: [Int: Set<Int>] = [:]
        var chain = 0
        // Every place in the call the current chain could be at, until a
        // later pair settles which one ("we should" can appear twice).
        var livePositions: [PairPosition] = []
        // Each matched pair's possible call positions, kept to pick one
        // consistent path per chain afterwards.
        var pairCandidates: [(word: Int, chain: Int, positions: [Int])] = []
        var lastMatchedWord: Int?
        for i in tokens.indices.dropLast() {
            let at = time(atToken: i)
            let matches = (positionsByPair[tokens[i].word + " " + tokens[i + 1].word] ?? []).filter {
                let systemLine = systemLines[$0.line]
                let near = window + nearbyFractionOfLine * (systemLine.end - systemLine.start)
                return overlappingSet.contains($0.line) && abs($0.time - at) <= near
            }
            guard !matches.isEmpty else { continue }
            var next: [PairPosition] = []
            if let lastMatchedWord, i - lastMatchedWord <= garbleGapWords + 1 {
                // The call may have a few words the mic garbled away, not more.
                let step = (i - lastMatchedWord) + garbleGapWords
                next = matches.filter { match in
                    livePositions.contains {
                        match.passage == $0.passage && match.position > $0.position && match.position <= $0.position + step
                    }
                }
            }
            if next.isEmpty { chain += 1 }
            livePositions = next.isEmpty ? matches : next
            for match in livePositions { linesOfChain[chain, default: []].insert(match.line) }
            lastMatchedWord = i
            chainOfToken[i] = chainOfToken[i] ?? chain
            chainOfToken[i + 1] = chain
            pairCandidates.append((i, chain, livePositions.map(\.position)))
        }

        // The call word each matched mic word lines up with: walk each chain
        // back from its last pair, taking the latest earlier position that
        // still leads to the next one, so a repeated pair ("a simple chip or a
        // regular chip") doesn't misplace the words.
        var callWordOfToken = [Int?](repeating: nil, count: tokens.count)
        var nextPosition: (chain: Int, position: Int)?
        for entry in pairCandidates.reversed() {
            let chosen: Int
            if let next = nextPosition, next.chain == entry.chain {
                chosen = entry.positions.filter { $0 < next.position }.max() ?? entry.positions.min()!
            } else {
                chosen = entry.positions.min()!
            }
            callWordOfToken[entry.word] = chosen
            if callWordOfToken[entry.word + 1] == nil { callWordOfToken[entry.word + 1] = chosen + 1 }
            nextPosition = (entry.chain, chosen)
        }

        func soundsLikeCall(_ word: String, lines: Set<Int>) -> Bool {
            let callWords = lines.reduce(into: Set<String>()) { $0.formUnion(systemWords[$1]) }
            if callWords.contains(word) { return true }
            if changesMeaning(word) { return false }
            return callWords.contains { looksMisheard(word, as: $0) }
        }

        // Echo needs the words said while the call lines they matched were
        // talking (plus the time the sound takes to reach the mic), the mic
        // audibly following the call around those words, and the mic not
        // leading.
        func isCallEcho(_ span: ClosedRange<Double>, matchedLines: Set<Int>) -> Bool {
            let speech = matchedLines.map { (systemLines[$0].start, systemLines[$0].end + echoDelay) }
            return fraction(of: span, insideSpans: speech) >= minimumTimeInsideSystemSpeech
                && callReachedMic(span) && !micLeadsCall(span)
        }

        // Short unmatched gaps inside one chain are garbled echo, when they
        // too fall inside the call speech that chain matched.
        var runChain = chainOfToken
        // A negation the call never had there ("we should NOT do it" against
        // "we should do it") is the local user's own. It's never cut, and the
        // matched words around it stay too (`insertions`), so the saved line
        // can't come out saying the opposite. Other extra words ("or A
        // regular chip") are speech-to-text noise and count as garble.
        var inserted = [Bool](repeating: false, count: tokens.count)
        var insertions: [(before: Int, after: Int)] = []
        let matchedTokens = chainOfToken.indices.filter { chainOfToken[$0] != nil }
        for (a, b) in zip(matchedTokens, matchedTokens.dropFirst()) where b > a + 1 && chainOfToken[a] == chainOfToken[b] {
            // Garble replaces call words; an insertion adds words.
            let callWordsBetween = (callWordOfToken[b] ?? 0) - (callWordOfToken[a] ?? 0) - 1
            if callWordsBetween < 1, (a + 1..<b).contains(where: { isNegation(tokens[$0].word) }) {
                for i in a + 1..<b { inserted[i] = true }
                insertions.append((a, b))
                continue
            }
            guard let chainId = chainOfToken[a], b - a - 1 <= garbleGapWords,
                  (a + 1..<b).allSatisfy({ soundsLikeCall(tokens[$0].word, lines: linesOfChain[chainId] ?? []) }),
                  isCallEcho(span(fromToken: a + 1, to: b), matchedLines: linesOfChain[chainId] ?? []) else { continue }
            for i in a + 1..<b { runChain[i] = chainId }
        }

        // In characters, so languages with short word units (Japanese,
        // Chinese) weigh the same as ones with long words.
        let letters = tokens.map { Double($0.word.count) }
        let matchedShare = zip(runChain, letters).reduce(0.0) { $0 + ($1.0 != nil ? $1.1 : 0) }
            / max(letters.reduce(0, +), 1)
        var keep = [Bool](repeating: true, count: tokens.count)
        var cutRuns: [(range: Range<Int>, span: ClosedRange<Double>, lines: Set<Int>)] = []
        var i = 0
        while i < tokens.count {
            guard let runId = runChain[i] else { i += 1; continue }
            var j = i
            while j < tokens.count, runChain[j] == runId { j += 1 }
            let runSpan = span(fromToken: i, to: j)
            let lines = linesOfChain[runId] ?? []
            // A short matched phrase in a mostly unmatched mic line is the
            // local user quoting the call ("Wait, the billing page is
            // blocked"): cut it only when most of the line matches the call.
            // Garbled echo matches in several short pieces that together
            // are most of the line.
            let runWords = j - i
            let eligibleRun = runWords >= minimumLongRunWords
                || (runWords >= minimumRunWords && matchedShare >= minimumMatchedShare)
            // A whole two-word line can be echo too, when the call line it
            // matches was itself that short ("Sounds good."). Over a longer
            // call sentence it is the local user saying the same words.
            let isWholeShortLine = i == 0 && j == tokens.count && j >= minimumWholeLineWords
                && lines.allSatisfy { systemWords[$0].count <= tokens.count + 1 }
            if eligibleRun || isWholeShortLine, isCallEcho(runSpan, matchedLines: lines) {
                cutRuns.append((i..<j, runSpan, lines))
            }
            i = j
        }
        // Keep the phrase around an inserted word whole.
        cutRuns.removeAll { run in
            insertions.contains { run.range.contains($0.before) || run.range.contains($0.after) }
        }
        // A negation or number the call didn't say, right next to a matched
        // phrase in the same sentence ("We cannot | ship the release",
        // "send fifty | units"), changes what that phrase means: keep the
        // phrase, so the line can't be saved as half a sentence. One in its own sentence
        // ("No, not that one.") doesn't touch the echo around it.
        let novelNegations = tokens.indices.filter {
            changesMeaning(tokens[$0].word) && !nearbyCallWords.contains(tokens[$0].word)
        }
        cutRuns.removeAll { run in
            novelNegations.contains { negation in
                let before = negation < run.range.lowerBound && run.range.lowerBound - negation <= 2
                    && !sentenceBreak(in: line.text, from: tokens[negation].range.upperBound, to: tokens[run.range.lowerBound].range.lowerBound)
                let after = negation >= run.range.upperBound && negation - run.range.upperBound <= 1
                    && !sentenceBreak(in: line.text, from: tokens[run.range.upperBound - 1].range.upperBound, to: tokens[negation].range.lowerBound)
                return before || after
            }
        }
        var removed: [ClosedRange<Double>] = []
        var removedLines = Set<Int>()
        for run in cutRuns {
            for k in run.range { keep[k] = false }
            removed.append(run.span)
            removedLines.formUnion(run.lines)
        }
        guard !removed.isEmpty else { return .unchanged }

        // A few words wedged between two cut runs, said while the call was
        // talking, are garbled echo too.
        var k = 0
        while k < tokens.count {
            guard keep[k] else { k += 1; continue }
            var end = k
            while end < tokens.count, keep[end] { end += 1 }
            let wedgeSpan = span(fromToken: k, to: end)
            if k > 0, end < tokens.count, end - k <= wedgedGarbleWords, !(k..<end).contains(where: { inserted[$0] }),
               (k..<end).allSatisfy({ soundsLikeCall(tokens[$0].word, lines: removedLines) }),
               isCallEcho(wedgeSpan, matchedLines: removedLines) {
                for index in k..<end { keep[index] = false }
                removed.append(wedgeSpan)
            }
            k = end
        }
        let kept = tokens.indices.filter { keep[$0] }
        guard let first = kept.first, let last = kept.last else { return .dropped }
        // A stub of under two words left inside the call's speech is garbled
        // echo; one said outside it ("Yes.") is the local user, and stays.
        if kept.count < minimumKeptWords, !kept.contains(where: { inserted[$0] }),
           kept.allSatisfy({ soundsLikeCall(tokens[$0].word, lines: removedLines) }),
           kept.allSatisfy({ isCallEcho(span(fromToken: $0, to: $0 + 1), matchedLines: removedLines) }) {
            return .dropped
        }
        // A reply kept after a cut echo can't have started before the call
        // line it echoed ended, when that line ended inside this mic line
        // (and likewise for words kept before an echo). Character position
        // alone would time the reply on top of the echo. When the call talks
        // on past the kept words (an interruption) the estimate stands, and
        // a clamp that would leave no time for the words is skipped.
        let estimatedStart = time(atToken: first)
        let estimatedEnd = min(line.end, time(atToken: last + 1))
        var keptStart = estimatedStart
        var keptEnd = estimatedEnd
        for run in cutRuns {
            if run.range.upperBound <= first, let lineEnd = run.lines.map({ systemLines[$0].end }).max(),
               lineEnd > keptStart, lineEnd < keptEnd - minimumKeptDuration {
                keptStart = lineEnd
            }
            if run.range.lowerBound > last, let lineStart = run.lines.map({ systemLines[$0].start }).min(),
               lineStart < keptEnd, lineStart > keptStart + minimumKeptDuration {
                keptEnd = lineStart
            }
        }
        return .trimmed(
            text: keptText(of: line.text, tokens: tokens, keep: keep),
            start: keptStart,
            end: max(keptStart, keptEnd),
            removed: removed
        )
    }

    /// Whether `heard` could be speech-to-text getting `said` slightly
    /// wrong: one is the other plus an ending of up to two letters ("case" /
    /// "cases"), or they differ in one letter ("though" / "through"). Words
    /// that differ more are different words ("fifty" / "fifteen", "wait" /
    /// "what") and are never cut as echo.
    static func looksMisheard(_ heard: String, as said: String) -> Bool {
        guard heard != said else { return true }
        let (short, long) = heard.count <= said.count ? (heard, said) : (said, heard)
        guard short.count >= 3 else { return false }
        if long.hasPrefix(short), long.count - short.count <= 2 { return true }
        return editDistanceIsOne(Array(heard), Array(said))
    }

    private static func editDistanceIsOne(_ a: [Character], _ b: [Character]) -> Bool {
        guard abs(a.count - b.count) <= 1, a != b else { return false }
        var i = 0, j = 0, edits = 0
        while i < a.count, j < b.count {
            if a[i] == b[j] { i += 1; j += 1; continue }
            edits += 1
            if edits > 1 { return false }
            if a.count > b.count { i += 1 } else if b.count > a.count { j += 1 } else { i += 1; j += 1 }
        }
        return edits + (a.count - i) + (b.count - j) <= 1
    }

    /// The line with each cut word removed along with the punctuation and
    /// spacing up to the next word, so what stays reads as it was written.
    private static func keptText(of original: String, tokens: [WordToken], keep: [Bool]) -> String {
        var result = String(original[original.startIndex..<(tokens.first?.range.lowerBound ?? original.endIndex)])
        for (index, token) in tokens.enumerated() where keep[index] {
            let next = index + 1 < tokens.count ? tokens[index + 1].range.lowerBound : original.endIndex
            result += original[token.range.lowerBound..<next]
        }
        let collapsed = result.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return collapsed.isEmpty ? result.trimmingCharacters(in: .whitespacesAndNewlines) : collapsed
    }

    /// Whether the text between two words ends a sentence.
    private static func sentenceBreak(in text: String, from: String.Index, to: String.Index) -> Bool {
        guard from < to else { return false }
        return text[from..<to].contains { ".?!。？！…".contains($0) }
    }

    /// Words that flip a sentence's meaning when added. Folded (no case or
    /// accents), as `wordTokens` produces them.
    static let negations: Set<String> = [
        "not", "no", "never", "nor", "none", "nothing", "neither", "cannot",
        "nicht", "kein", "keine", "nie", "pas", "ne", "jamais", "non", "nunca", "nao",
        "niet", "geen", "nej", "inte", "ikke", "ani",
        // The system word breaker's pieces: 不 / 没有 / 不会 in Chinese,
        // ない / ませ (of しません) / なかっ / ず in Japanese.
        "不", "没", "沒", "没有", "沒有", "不会", "不會", "不要", "别", "別",
        "ない", "ませ", "ません", "なかっ", "ず", "아니", "안", "못",
    ]

    /// Number words, for `changesMeaning`. Folded, as `wordTokens` makes them.
    static let numberWords: Set<String> = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen",
        "nineteen", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety",
        "hundred", "thousand", "million", "billion", "half", "double", "twice",
    ]

    /// Words a local correction hinges on: negations and numbers.
    static func changesMeaning(_ word: String) -> Bool {
        isNegation(word) || numberWords.contains(word) || word.contains(where: \.isNumber)
    }

    static func isNegation(_ word: String) -> Bool {
        negations.contains(word) || word.hasSuffix("n't") || word.hasSuffix("n’t")
    }

    struct WordToken {
        let range: Range<String.Index>
        let word: String
    }

    /// Words as the system's word breaker sees them (works for languages
    /// without spaces, like Japanese and Chinese), folded for comparison.
    static func wordTokens(in text: String) -> [WordToken] {
        var tokens: [WordToken] = []
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .byWords) { substring, range, _, _ in
            guard let substring else { return }
            let word = substring.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            if !word.isEmpty { tokens.append(WordToken(range: range, word: word)) }
        }
        return tokens
    }

    /// Lowercased words with case, accents and punctuation folded away, so
    /// two speech-to-text passes over the same audio compare equal.
    static func words(in text: String) -> [String] {
        wordTokens(in: text).map(\.word)
    }

    /// Share of `range` covered by the union of `spans`.
    static func fraction(of range: ClosedRange<Double>, insideSpans spans: [(Double, Double)]) -> Double {
        let duration = range.upperBound - range.lowerBound
        guard duration > 0 else {
            return spans.contains { $0.0 <= range.lowerBound && range.lowerBound <= $0.1 } ? 1 : 0
        }
        var covered = 0.0
        var cursor = range.lowerBound
        for (spanStart, spanEnd) in spans.sorted(by: { $0.0 < $1.0 }) {
            let from = max(spanStart, cursor)
            let to = min(spanEnd, range.upperBound)
            if to > from {
                covered += to - from
                cursor = to
            }
        }
        return covered / duration
    }
}
