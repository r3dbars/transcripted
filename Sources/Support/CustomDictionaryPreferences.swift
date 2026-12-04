import Foundation

/// The user's custom dictionary, stored as one preference string. The line
/// format and parse rules are `CustomDictionaryFormat`, and every write goes
/// through `CustomDictionaryTransaction` (both shared with the CLI, which
/// writes the same preference from another process).
enum CustomDictionaryPreferences {
    private static let rawTextKey = CustomDictionaryFormat.preferenceKey
    static let maxRawTextLength = CustomDictionaryFormat.maxRawTextLength

    static func rawText(userDefaults: UserDefaults = .standard) -> String {
        userDefaults.string(forKey: rawTextKey) ?? ""
    }

    /// The saved text re-read from cfprefsd, so a write by another process
    /// (the CLI) is seen even if this process has the old value cached.
    static func freshRawText(
        userDefaults: UserDefaults = .standard,
        domain: String = Bundle.main.bundleIdentifier ?? "com.justinbetker.draft"
    ) -> String {
        CFPreferencesAppSynchronize(domain as CFString)
        return rawText(userDefaults: userDefaults)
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

    /// The one way the app writes the dictionary: under the shared lock,
    /// `change` gets the text as saved right now (re-read, so a CLI write is
    /// never missed) and returns what to save, or nil for nothing. Returns
    /// the saved text. About 0.1 ms uncontended, so Settings runs it per
    /// keystroke on the main actor; the CLI holds the lock only for its own
    /// read-append-write.
    @discardableResult
    static func commit(
        userDefaults: UserDefaults = .standard,
        domain: String = Bundle.main.bundleIdentifier ?? "com.justinbetker.draft",
        lockURL: URL = FileManager.default.transcriptedAppSupportDir
            .appendingPathComponent(CustomDictionaryLockFile.name, isDirectory: false),
        _ change: (String) throws -> String?
    ) throws -> String {
        try CustomDictionaryTransaction.run(defaults: userDefaults, domain: domain, lockURL: lockURL) { current in
            try change(current).map(clampedRawText)
        }
    }
}

/// The line under the dictionary editor after a save, or nil.
enum CustomDictionarySaveNote {
    static func text(saveFailed: Bool, droppedLocal: Bool) -> String? {
        if saveFailed { return "Couldn't save the dictionary just now. Your next change will try again." }
        if droppedLocal {
            return "The dictionary is full (\(CustomDictionaryFormat.maxEntries) rules or \(CustomDictionaryFormat.maxRawTextLength.formatted()) characters). Rows past the limit aren't saved; remove some to make room."
        }
        return nil
    }
}

/// Fits an editor's text into both format limits without dropping a rule
/// that is already saved: when it doesn't fit, the editor's own new lines
/// past the limit are the ones left out (the editor says so).
enum CustomDictionaryCapacity {
    static func fit(desired: String, committed: String) -> (raw: String, droppedLocal: Bool) {
        let lines = desired.components(separatedBy: .newlines)
        let parsedLines = lines.map { CustomDictionaryFormat.entries(from: $0).first }
        var seen = Set<String>()
        var unique = 0
        for entry in parsedLines.compactMap({ $0 }) where seen.insert(CustomDictionaryFormat.matchKey(entry.spoken)).inserted {
            unique += 1
        }
        if unique <= CustomDictionaryFormat.maxEntries, desired.count <= CustomDictionaryFormat.maxRawTextLength {
            return (desired, false)
        }

        let saved = Set(CustomDictionaryFormat.entries(from: committed))
        let isSaved = parsedLines.map { $0.map(saved.contains) ?? false }
        var budgetEntries = CustomDictionaryFormat.maxEntries - isSaved.filter { $0 }.count
        var budgetCharacters = CustomDictionaryFormat.maxRawTextLength
            - zip(lines, isSaved).filter(\.1).map { $0.0.count + 1 }.reduce(0, +)
        var kept: [String] = []
        var dropped = false
        for (index, line) in lines.enumerated() {
            if isSaved[index] {
                kept.append(line)
            } else if parsedLines[index] == nil {
                continue
            } else if budgetEntries > 0, line.count + 1 <= budgetCharacters {
                kept.append(line)
                budgetEntries -= 1
                budgetCharacters -= line.count + 1
            } else {
                dropped = true
            }
        }
        return (kept.joined(separator: "\n"), dropped)
    }
}

/// What the app does when the user presses Add on an assistant's request:
/// one transaction that appends the request's rules the same way the CLI
/// does. Rules already there are skipped; a request that doesn't fit saves
/// nothing.
enum CustomDictionaryApproval {
    enum Outcome: Equatable, Sendable {
        case added(Int)
        case nothingNew
        case full(String)
        case failed(String)
    }

    static func add(
        _ request: CustomDictionaryRequest,
        commit: ((String) throws -> String?) throws -> String = { try CustomDictionaryPreferences.commit($0) }
    ) -> Outcome {
        var outcome = Outcome.nothingNew
        do {
            _ = try commit { current in
                let plan = CustomDictionaryMergePlan(requested: request.entries, existingRaw: current)
                if let problem = plan.capacityProblem {
                    outcome = .full(problem)
                    return nil
                }
                outcome = plan.toAdd.isEmpty ? .nothingNew : .added(plan.toAdd.count)
                return plan.updatedRaw
            }
        } catch let error as CustomDictionaryTransactionError {
            return .failed(error.message)
        } catch {
            return .failed("The dictionary didn't save. Try again in a moment.")
        }
        return outcome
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
        try? NSRegularExpression(pattern: CustomDictionaryFormat.matcherPattern(for: spoken), options: [.caseInsensitive])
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
