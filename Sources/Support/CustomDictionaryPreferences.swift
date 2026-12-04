import Foundation

/// The user's custom dictionary, stored as one preference string. The line
/// format and parse rules are `CustomDictionaryFormat` (shared with the MCP
/// helper and CLI, which append words to the same preference).
enum CustomDictionaryPreferences {
    private static let rawTextKey = CustomDictionaryFormat.preferenceKey
    static let maxRawTextLength = CustomDictionaryFormat.maxRawTextLength

    static func rawText(userDefaults: UserDefaults = .standard) -> String {
        userDefaults.string(forKey: rawTextKey) ?? ""
    }

    static func setRawText(_ rawText: String, userDefaults: UserDefaults = .standard) {
        userDefaults.set(clampedRawText(rawText), forKey: rawTextKey)
    }

    private static let parsedCacheLock = NSLock()
    private static nonisolated(unsafe) var parsedCache: (raw: String, entries: [CustomDictionaryEntry])?

    /// Read on every call, so words another process (the MCP helper, the CLI)
    /// writes to the preference apply to the next dictation or transcript.
    static func entries(userDefaults: UserDefaults = .standard) -> [CustomDictionaryEntry] {
        let raw = clampedRawText(rawText(userDefaults: userDefaults))
        parsedCacheLock.lock()
        defer { parsedCacheLock.unlock() }
        if let cached = parsedCache, cached.raw == raw {
            return cached.entries
        }
        let parsed = entries(from: raw)
        parsedCache = (raw, parsed)
        return parsed
    }

    static func entries(from rawText: String) -> [CustomDictionaryEntry] {
        CustomDictionaryFormat.entries(from: rawText)
    }

    static func clampedRawText(_ rawText: String) -> String {
        CustomDictionaryFormat.clampedRawText(rawText)
    }
}

/// What changed in the stored dictionary since an editor last saved it, when
/// another process (the MCP helper, the CLI) wrote in between. The editor
/// merges this into its rows instead of saving its stale copy over it.
struct CustomDictionaryOutsideChange: Equatable {
    /// Rules stored now that the editor's last save didn't have (a new heard
    /// phrase, or a known one with a different fix).
    let added: [CustomDictionaryEntry]
    /// Match keys of rules the editor last saved that are gone or now have a
    /// different fix.
    let removedKeys: Set<String>

    init(lastSaved: String, stored: String) {
        let before = Set(CustomDictionaryFormat.entries(from: lastSaved))
        let after = CustomDictionaryFormat.entries(from: stored)
        let afterSet = Set(after)
        added = after.filter { !before.contains($0) }
        removedKeys = Set(before.filter { !afterSet.contains($0) }.map { CustomDictionaryFormat.matchKey($0.spoken) })
    }

    var isEmpty: Bool { added.isEmpty && removedKeys.isEmpty }
}

extension UserDefaults {
    /// KVO handle for the dictionary preference. Fires for writes from other
    /// processes too, so an open Settings editor can reload instead of
    /// overwriting words an agent just added.
    @objc dynamic var customDictionaryRawText: String? {
        string(forKey: CustomDictionaryFormat.preferenceKey)
    }
}

enum CustomDictionaryTextProcessor {
    private struct CompiledEntry {
        let regex: NSRegularExpression
        let template: String

        init?(entry: CustomDictionaryEntry) {
            guard let regex = CustomDictionaryTextProcessor.matcher(for: entry.spoken) else {
                return nil
            }
            self.regex = regex
            self.template = NSRegularExpression.escapedTemplate(for: entry.replacement)
        }

        func apply(to text: String) -> String {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            return regex.stringByReplacingMatches(
                in: text,
                options: [],
                range: range,
                withTemplate: template
            )
        }
    }

    private struct CompiledDictionary {
        let entries: [CustomDictionaryEntry]
        let compiledEntries: [CompiledEntry]
    }

    // Compiling one regex per entry on every dictation segment and meeting
    // transcript chunk is the expensive part of this processor, so the sorted +
    // compiled form is cached and reused while the dictionary is unchanged.
    // There is no change notification for the underlying preference; keying the
    // cache on the parsed entries value keeps it correct because the entries
    // change exactly when the persisted raw text does. Guarded by a lock since
    // dictation, meetings, and the Settings preview can call in concurrently.
    private static let cacheLock = NSLock()
    private static nonisolated(unsafe) var cachedDictionary: CompiledDictionary?

    static func apply(
        to text: String,
        entries: [CustomDictionaryEntry] = CustomDictionaryPreferences.entries()
    ) -> String {
        guard !text.isEmpty, !entries.isEmpty else { return text }

        return compiledEntries(for: entries).reduce(text) { currentText, compiledEntry in
            compiledEntry.apply(to: currentText)
        }
    }

    private static func compiledEntries(for entries: [CustomDictionaryEntry]) -> [CompiledEntry] {
        cacheLock.lock()
        defer { cacheLock.unlock() }

        if let cached = cachedDictionary, cached.entries == entries {
            return cached.compiledEntries
        }

        let compiledEntries = entries
            .sorted { lhs, rhs in
                lhs.spoken.count == rhs.spoken.count
                    ? lhs.spoken.localizedCaseInsensitiveCompare(rhs.spoken) == .orderedAscending
                    : lhs.spoken.count > rhs.spoken.count
            }
            .compactMap(CompiledEntry.init(entry:))

        cachedDictionary = CompiledDictionary(entries: entries, compiledEntries: compiledEntries)
        return compiledEntries
    }

    /// The same case-insensitive, word-bounded matcher live transcription uses,
    /// so fixing past meetings from the dictionary matches exactly what a new
    /// meeting would have corrected.
    static func matcher(for spoken: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern(for: spoken), options: [.caseInsensitive])
    }

    private static func pattern(for spoken: String) -> String {
        let corePattern = spoken
            .split(whereSeparator: \.isWhitespace)
            .map { NSRegularExpression.escapedPattern(for: String($0)) }
            .joined(separator: #"\s+"#)

        let leadingBoundary = needsLeadingBoundary(spoken) ? #"(?<![\p{L}\p{N}_])"# : ""
        let trailingBoundary = needsTrailingBoundary(spoken) ? #"(?![\p{L}\p{N}_])"# : ""
        return leadingBoundary + corePattern + trailingBoundary
    }

    private static func needsLeadingBoundary(_ term: String) -> Bool {
        guard let scalar = term.unicodeScalars.first else { return false }
        return isWordScalar(scalar)
    }

    private static func needsTrailingBoundary(_ term: String) -> Bool {
        guard let scalar = term.unicodeScalars.last else { return false }
        return isWordScalar(scalar)
    }

    private static func isWordScalar(_ scalar: UnicodeScalar) -> Bool {
        scalar == "_" || CharacterSet.alphanumerics.contains(scalar)
    }
}

/// What a segment-based engine (Whisper) returns for one transcription: its
/// segment texts joined and trimmed, then run through the user's custom
/// dictionary. The dictionary is a no-op when it's empty.
struct SegmentedEngineTranscript: Equatable {
    /// Joined and trimmed, before dictionary corrections.
    let uncorrected: String
    /// What the engine hands back.
    let text: String

    init(
        segmentTexts: [String],
        entries: [CustomDictionaryEntry] = CustomDictionaryPreferences.entries()
    ) {
        uncorrected = segmentTexts
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        text = CustomDictionaryTextProcessor.apply(to: uncorrected, entries: entries)
    }
}
