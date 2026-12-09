// CustomDictionaryFormat.swift
//
// SYNCED COPY — this exact file exists byte-identically in two places:
//
//   - Sources/Support/CustomDictionaryFormat.swift (the app target)
//   - Tools/TranscriptedCaptureKit/Sources/TranscriptedCaptureKit/CustomDictionaryFormat.swift
//     (TranscriptedCaptureKit, behind the MCP helper's add_dictionary_words
//     and the CLI's add-dictionary-words)
//
// The custom dictionary is one preference string: a line per rule, either a
// plain term ("PostHog") or "heard -> fix" ("post hog -> PostHog"). The app
// reads it on every dictation and meeting transcript; the app's Settings, its
// approval prompt and the CLI write it. All of them must parse, match, check
// and merge it the same way, so the rules live here. The two build units
// can't share a module, so this is a duplicated file, like
// CaptureLibraryPathSafety.swift.
//
// EDIT BOTH FILES TOGETHER. `scripts/dev/check-synced-copies.py` fails if
// they differ by a byte. Pure Foundation, no other imports.

import Foundation

struct CustomDictionaryEntry: Hashable, Sendable {
    let spoken: String
    let replacement: String
}

enum CustomDictionaryFormat {
    /// The preference key, in the app's defaults domain.
    static let preferenceKey = "customDictionaryRawText"
    static let maxEntries = 200
    static let maxLineLength = 140
    static let maxRawTextLength = 12_000
    /// Splits "heard -> fix"; the first one found on a line wins.
    static let delimiters = ["->", "=>", "="]
    /// Stripped from the start of a line, so pasted lists work.
    static let bulletPrefixes = ["- ", "* ", "• "]

    static func clampedRawText(_ rawText: String) -> String {
        String(rawText.prefix(maxRawTextLength))
    }

    /// The rules the app uses: the first rule for a heard phrase wins (case
    /// doesn't matter), and at most `maxEntries` count.
    static func entries(from rawText: String) -> [CustomDictionaryEntry] {
        var entries: [CustomDictionaryEntry] = []
        var seenSources = Set<String>()

        for rawLine in clampedRawText(rawText).components(separatedBy: .newlines) {
            guard let entry = entry(from: rawLine) else { continue }
            let key = matchKey(entry.spoken)
            guard !seenSources.contains(key) else { continue }

            entries.append(entry)
            seenSources.insert(key)

            if entries.count >= maxEntries {
                break
            }
        }

        return entries
    }

    /// The line that saves `entry`: the bare term when nothing is replaced.
    static func line(for entry: CustomDictionaryEntry) -> String {
        entry.spoken == entry.replacement ? entry.spoken : "\(entry.spoken) -> \(entry.replacement)"
    }

    /// Whitespace runs collapsed to one space, ends trimmed.
    static func normalizedTerm(_ term: String) -> String {
        term
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Two heard phrases with the same key are the same rule.
    static func matchKey(_ term: String) -> String {
        normalizedTerm(term).lowercased()
    }

    // MARK: Matching

    /// The case-insensitive, word-bounded pattern transcription uses to find
    /// a heard phrase. The app compiles it with `.caseInsensitive`.
    static func matcherPattern(for spoken: String) -> String {
        let corePattern = spoken
            .split(whereSeparator: \.isWhitespace)
            .map { NSRegularExpression.escapedPattern(for: String($0)) }
            .joined(separator: #"\s+"#)

        let leadingBoundary = startsWithWordCharacter(spoken) ? "(?<!\(boundaryWordClass))" : ""
        let trailingBoundary = endsWithWordCharacter(spoken) ? "(?!\(boundaryWordClass))" : ""
        return leadingBoundary + corePattern + trailingBoundary
    }

    /// Letters, digits and "_" end a word, except Chinese and Japanese
    /// characters: that text has no spaces, so a term next to one still matches.
    private static let boundaryWordClass = #"[[\p{L}\p{N}_]--[\p{Han}\p{Hiragana}\p{Katakana}\x{30FC}]]"#

    /// True when transcription would treat the two heard phrases as one: the
    /// same key, or either one's matcher matches the whole of the other
    /// (case folding can make "Groß" match "GROSS").
    static func isEquivalentHeard(_ first: String, _ second: String) -> Bool {
        HeardMatcher(first).isEquivalent(to: HeardMatcher(second))
    }

    /// One heard phrase, compiled once, for comparing against many others
    /// (a merge compares every new rule with every saved one).
    struct HeardMatcher {
        let key: String
        let normalized: String
        private let wholeMatch: NSRegularExpression?

        init(_ spoken: String) {
            normalized = CustomDictionaryFormat.normalizedTerm(spoken)
            key = normalized.lowercased()
            wholeMatch = try? NSRegularExpression(
                pattern: "^(?:" + CustomDictionaryFormat.matcherPattern(for: normalized) + ")$",
                options: [.caseInsensitive]
            )
        }

        func isEquivalent(to other: HeardMatcher) -> Bool {
            key == other.key || matchesWhole(other.normalized) || other.matchesWhole(normalized)
        }

        private func matchesWhole(_ text: String) -> Bool {
            guard let wholeMatch else { return false }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            return wholeMatch.firstMatch(in: text, options: [], range: range) != nil
        }
    }

    private static func startsWithWordCharacter(_ term: String) -> Bool {
        guard let scalar = term.unicodeScalars.first else { return false }
        return isWordScalar(scalar)
    }

    private static func endsWithWordCharacter(_ term: String) -> Bool {
        guard let scalar = term.unicodeScalars.last else { return false }
        return isWordScalar(scalar)
    }

    private static func isWordScalar(_ scalar: UnicodeScalar) -> Bool {
        scalar == "_" || CharacterSet.alphanumerics.contains(scalar)
    }

    // MARK: Parsing

    private static func entry(from rawLine: String) -> CustomDictionaryEntry? {
        let line = stripCommonBulletPrefix(rawLine)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !line.isEmpty else { return nil }

        let limitedLine = String(line.prefix(maxLineLength))
        let parts = splitCorrection(limitedLine)
        let spoken = normalizedTerm(parts.spoken)
        let replacement = normalizedTerm(parts.replacement)

        guard !spoken.isEmpty, !replacement.isEmpty else { return nil }
        return CustomDictionaryEntry(spoken: spoken, replacement: replacement)
    }

    private static func splitCorrection(_ line: String) -> (spoken: String, replacement: String) {
        for delimiter in delimiters {
            if let range = line.range(of: delimiter) {
                return (
                    String(line[..<range.lowerBound]),
                    String(line[range.upperBound...])
                )
            }
        }

        return (line, line)
    }

    private static func stripCommonBulletPrefix(_ line: String) -> String {
        var result = line.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in bulletPrefixes {
            if result.hasPrefix(prefix) {
                result.removeFirst(prefix.count)
                break
            }
        }
        return result
    }
}

// MARK: - Checking words an agent or the CLI sends

/// A word that can't be added, with the fix in words. Nothing was written.
struct CustomDictionaryInputProblem: Error, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
}

enum CustomDictionaryValidation {
    static let maxAdditionsPerCall = 20
    static let maxTermLength = 60
    /// A character can be many bytes (combining marks), so bytes are capped
    /// too; it keeps a request file small.
    static let maxTermBytes = 240

    /// Normalized rules in request order, duplicates folded. Throws on the
    /// first problem, naming the word and the fix. `term` is the right
    /// spelling; `heard` (optional) is what transcription wrote.
    static func validated(_ words: [(term: String, heard: String?)]) throws -> [CustomDictionaryEntry] {
        guard !words.isEmpty else {
            throw CustomDictionaryInputProblem("Send at least one word: {\"words\":[{\"term\":\"PostHog\"}]}.")
        }
        guard words.count <= maxAdditionsPerCall else {
            throw CustomDictionaryInputProblem(
                "Too many words in one call (\(words.count)). Send at most \(maxAdditionsPerCall) at a time."
            )
        }

        var entries: [CustomDictionaryEntry] = []
        var matchers: [CustomDictionaryFormat.HeardMatcher] = []
        for (position, word) in words.enumerated() {
            let label = "Word \(position + 1)"
            let term = try checkedPhrase(word.term, field: "term", label: label)
            var spoken = term
            if let rawHeard = word.heard,
               !rawHeard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let heard = try checkedPhrase(rawHeard, field: "heard", label: label)
                // Same words in other capitals: the bare term already fixes it.
                if !CustomDictionaryFormat.isEquivalentHeard(heard, term) {
                    spoken = heard
                }
            }
            if isOnlyCommonWords(spoken) {
                let field = spoken == term ? "term" : "heard"
                throw CustomDictionaryInputProblem(
                    "\(label): \"\(spoken)\" is only common words, so as a \(field) it would rewrite ordinary speech everywhere. Use the distinctive word or phrase."
                )
            }

            let entry = CustomDictionaryEntry(spoken: spoken, replacement: term)
            let matcher = CustomDictionaryFormat.HeardMatcher(spoken)
            if let index = matchers.firstIndex(where: { $0.isEquivalent(to: matcher) }) {
                let earlier = entries[index]
                guard earlier.replacement == entry.replacement else {
                    throw CustomDictionaryInputProblem(
                        "\(label): \"\(spoken)\" is sent twice with different terms (\"\(earlier.replacement)\" and \"\(entry.replacement)\"). Send one."
                    )
                }
                continue
            }
            entries.append(entry)
            matchers.append(matcher)
        }
        return entries
    }

    private static func checkedPhrase(_ raw: String, field: String, label: String) throws -> String {
        if raw.unicodeScalars.contains(where: { CharacterSet.newlines.contains($0) }) {
            throw CustomDictionaryInputProblem("\(label): \(field) must be one line.")
        }
        let phrase = CustomDictionaryFormat.normalizedTerm(raw)
        guard !phrase.isEmpty else {
            throw CustomDictionaryInputProblem("\(label): \(field) is empty.")
        }
        guard phrase.count <= maxTermLength, phrase.utf8.count <= maxTermBytes else {
            throw CustomDictionaryInputProblem(
                "\(label): \(field) is \(phrase.count) characters; the limit is \(maxTermLength). Send the word or short phrase only."
            )
        }
        if phrase.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            throw CustomDictionaryInputProblem("\(label): \(field) has control characters.")
        }
        if let delimiter = CustomDictionaryFormat.delimiters.first(where: { phrase.contains($0) }) {
            throw CustomDictionaryInputProblem(
                "\(label): \(field) can't contain \"\(delimiter)\". Put what was heard in heard and the right spelling in term."
            )
        }
        if CustomDictionaryFormat.bulletPrefixes.contains(where: { phrase.hasPrefix($0.trimmingCharacters(in: .whitespaces)) }) {
            throw CustomDictionaryInputProblem("\(label): \(field) can't start with a list marker (-, *, •).")
        }
        guard phrase.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else {
            throw CustomDictionaryInputProblem("\(label): \(field) needs at least one letter or digit.")
        }
        return phrase
    }

    /// Words so common that a rule built from them alone would rewrite normal
    /// speech ("the -> The", "and -> AND"). A guard against a careless call,
    /// not a dictionary of English.
    private static let commonWords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "if", "so", "of", "to", "in", "on", "at", "by", "for", "with",
        "from", "up", "out", "as", "is", "are", "was", "were", "be", "been", "am", "do", "does", "did",
        "have", "has", "had", "i", "you", "he", "she", "it", "we", "they", "me", "him", "her", "us", "them",
        "my", "your", "our", "their", "this", "that", "these", "those", "what", "which", "who", "how",
        "when", "where", "why", "not", "no", "yes", "can", "will", "would", "could", "should", "just",
        "like", "okay", "ok", "um", "uh", "yeah", "oh", "well", "very", "really", "there", "here", "then",
        "than", "all", "some", "any", "one", "two", "get", "got", "go", "know", "think", "right",
    ]

    private static func isOnlyCommonWords(_ phrase: String) -> Bool {
        let words = phrase.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        return !words.isEmpty && words.allSatisfy { commonWords.contains($0) }
    }
}

// MARK: - Merging new rules into the saved text

enum CustomDictionaryAddOutcomeKind: String, Sendable {
    case added
    case alreadyPresent = "already_present"
    /// The heard phrase already has a different fix. The existing fix is not
    /// reported: it can be private, and the reply may leave this Mac.
    case conflict
}

struct CustomDictionaryMergePlan: Equatable {
    let outcomes: [(entry: CustomDictionaryEntry, kind: CustomDictionaryAddOutcomeKind)]
    /// The text to save, or nil when nothing is new.
    let updatedRaw: String?
    /// Why the new rules don't fit, when they don't. Nothing should be saved.
    let capacityProblem: String?

    var toAdd: [CustomDictionaryEntry] { outcomes.filter { $0.kind == .added }.map(\.entry) }

    static func == (lhs: CustomDictionaryMergePlan, rhs: CustomDictionaryMergePlan) -> Bool {
        lhs.updatedRaw == rhs.updatedRaw && lhs.capacityProblem == rhs.capacityProblem
            && lhs.outcomes.map(\.entry) == rhs.outcomes.map(\.entry)
            && lhs.outcomes.map(\.kind) == rhs.outcomes.map(\.kind)
    }

    /// Classifies each requested rule against `existingRaw` with the same
    /// matching transcription uses, and appends only new ones. Existing lines
    /// are kept byte for byte. Both format limits are checked on the result.
    init(requested: [CustomDictionaryEntry], existingRaw: String) {
        let existing = CustomDictionaryFormat.entries(from: existingRaw)
        // Same key first (a dictionary lookup), regex equivalence only for
        // the rest, with each phrase compiled once: 200 saved x 20 new stays
        // in the milliseconds.
        var byKey: [String: CustomDictionaryEntry] = [:]
        for entry in existing where byKey[CustomDictionaryFormat.matchKey(entry.spoken)] == nil {
            byKey[CustomDictionaryFormat.matchKey(entry.spoken)] = entry
        }
        var existingMatchers: [(entry: CustomDictionaryEntry, matcher: CustomDictionaryFormat.HeardMatcher)]?
        var outcomes: [(entry: CustomDictionaryEntry, kind: CustomDictionaryAddOutcomeKind)] = []
        for entry in requested {
            let current: CustomDictionaryEntry?
            if let sameKey = byKey[CustomDictionaryFormat.matchKey(entry.spoken)] {
                current = sameKey
            } else {
                let matchers = existingMatchers ?? existing.map { ($0, CustomDictionaryFormat.HeardMatcher($0.spoken)) }
                existingMatchers = matchers
                let wanted = CustomDictionaryFormat.HeardMatcher(entry.spoken)
                current = matchers.first(where: { $0.matcher.isEquivalent(to: wanted) })?.entry
            }
            if let current {
                outcomes.append((entry, current.replacement == entry.replacement ? .alreadyPresent : .conflict))
            } else {
                outcomes.append((entry, .added))
            }
        }
        self.outcomes = outcomes

        let toAdd = outcomes.filter { $0.kind == .added }.map(\.entry)
        guard !toAdd.isEmpty else {
            updatedRaw = nil
            capacityProblem = nil
            return
        }
        let lines = toAdd.map(CustomDictionaryFormat.line(for:)).joined(separator: "\n")
        let separator = existingRaw.isEmpty || existingRaw.hasSuffix("\n") ? "" : "\n"
        let candidate = existingRaw + separator + lines
        let parsed = Set(CustomDictionaryFormat.entries(from: candidate))
        if existing.count + toAdd.count > CustomDictionaryFormat.maxEntries {
            updatedRaw = nil
            capacityProblem = "The dictionary has \(existing.count) of \(CustomDictionaryFormat.maxEntries) rules, so \(toAdd.count) new ones don't fit. Remove old rules under Corrections in Transcripted › Settings › Advanced first."
        } else if candidate.count > CustomDictionaryFormat.maxRawTextLength || !toAdd.allSatisfy(parsed.contains) {
            updatedRaw = nil
            capacityProblem = "The dictionary text is near its \(CustomDictionaryFormat.maxRawTextLength)-character limit, so these words don't fit. Remove old rules under Corrections in Transcripted › Settings › Advanced first."
        } else {
            updatedRaw = candidate
            capacityProblem = nil
        }
    }
}
