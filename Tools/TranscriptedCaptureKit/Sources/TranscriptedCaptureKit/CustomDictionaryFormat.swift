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
// reads it on every dictation and meeting transcript; the helper tools append
// to it. Both sides must parse it the same way, or a tool would report a word
// as added that the app then ignores. The two build units can't share a
// module, so this is a duplicated file, like CaptureLibraryPathSafety.swift.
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
