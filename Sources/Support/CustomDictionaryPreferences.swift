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
        lockTimeout: TimeInterval = 10,
        _ change: (String) throws -> String?
    ) throws -> String {
        try CustomDictionaryTransaction.run(
            defaults: userDefaults,
            domain: domain,
            lockURL: lockURL,
            lockTimeout: lockTimeout
        ) { current in
            try change(current).map(clampedRawText)
        }
    }

    /// How long a Settings keystroke waits for the lock on the main actor.
    /// Uncontended it's free; if a CLI holds it longer, that keystroke's save
    /// fails visibly and the next one tries again, instead of freezing the UI.
    static let editorLockTimeout: TimeInterval = 0.15
}

/// The line under the dictionary editor after a save, or nil.
enum CustomDictionarySaveNote {
    static func text(
        saveFailed: Bool,
        droppedLocal: Bool,
        conflicted: Bool = false,
        delimiterRow: Bool = false
    ) -> String? {
        if saveFailed { return "Couldn't save the dictionary just now. Your next change will try again." }
        if droppedLocal {
            return "The dictionary is full (\(CustomDictionaryFormat.maxEntries) rules or \(CustomDictionaryFormat.maxRawTextLength.formatted()) characters). Changes past the limit aren't saved; remove some rules to make room."
        }
        if conflicted {
            return "A rule for the same words was just saved from outside this window, so it replaced your unsaved row."
        }
        if delimiterRow {
            return "A word can't contain \"->\", \"=>\" or \"=\", so that row isn't saved."
        }
        return nil
    }
}

extension CustomDictionaryFormat {
    /// True when a field holds "->", "=>" or "=".
    static func containsRuleDelimiter(_ field: String) -> Bool {
        delimiters.contains { field.contains($0) }
    }

    /// True when an editor row would read back as a different rule once
    /// saved. A row saves as "Mistake -> Fix" and reads back split at the
    /// first "->", so only a Mistake holding "->", or a bare word (no Fix)
    /// holding "->", "=>" or "=", splits in the wrong place ("E=mc2" alone
    /// would rewrite every "E"). A Fix like "=" or "E=mc²" reads back fine.
    static func editorRowSplitsAtDelimiter(spoken: String, replacement: String) -> Bool {
        let spoken = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        let replacement = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        let isBareWord = replacement.isEmpty || replacement == spoken
        return spoken.contains("->") || (isBareWord && containsRuleDelimiter(spoken))
    }

    /// The line an editor row saves as, or nil for a blank row or one that
    /// would read back as a different rule (it stays on screen unsaved).
    static func editorLine(spoken: String, replacement: String) -> String? {
        let spoken = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        let replacement = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty, !editorRowSplitsAtDelimiter(spoken: spoken, replacement: replacement) else {
            return nil
        }
        if replacement.isEmpty || replacement == spoken {
            return spoken
        }
        return "\(spoken) -> \(replacement)"
    }
}

/// Fits an editor's text into both format limits without dropping a rule
/// that is already saved. When it doesn't fit, the editor's own changes past
/// the limit are left out: a new row isn't saved, and an edited rule keeps
/// its saved version (the editor says so).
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

        let savedEntries = CustomDictionaryFormat.entries(from: committed)
        let saved = Set(savedEntries)
        var savedByKey: [String: CustomDictionaryEntry] = [:]
        for entry in savedEntries { savedByKey[CustomDictionaryFormat.matchKey(entry.spoken)] = entry }

        // Reserve room for every saved rule the text still has, in its saved
        // or edited form: an edit that doesn't fit falls back to the saved
        // line, so its cost is reserved up front.
        var budgetEntries = CustomDictionaryFormat.maxEntries
        var budgetCharacters = CustomDictionaryFormat.maxRawTextLength
        var reserved = Set<String>()
        for (index, entry) in parsedLines.enumerated() {
            guard let entry else { continue }
            let key = CustomDictionaryFormat.matchKey(entry.spoken)
            guard let original = savedByKey[key], reserved.insert(key).inserted else { continue }
            let cost = saved.contains(entry) ? lines[index].count : CustomDictionaryFormat.line(for: original).count
            budgetEntries -= 1
            budgetCharacters -= cost + 1
        }

        var kept: [String] = []
        var dropped = false
        var placed = Set<String>()
        for (index, line) in lines.enumerated() {
            guard let entry = parsedLines[index] else { continue }
            let key = CustomDictionaryFormat.matchKey(entry.spoken)
            guard placed.insert(key).inserted else { continue }
            if saved.contains(entry) {
                kept.append(line)
            } else if let original = savedByKey[key] {
                // An edit of a saved rule: keep the edit only if its extra
                // length fits, else keep the saved line.
                let extra = line.count - CustomDictionaryFormat.line(for: original).count
                if extra <= budgetCharacters {
                    kept.append(line)
                    budgetCharacters -= max(extra, 0)
                } else {
                    kept.append(CustomDictionaryFormat.line(for: original))
                    dropped = true
                }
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
/// does. Rules already there are skipped and rules whose words already have a
/// different fix are left out (and counted, so the prompt can say so); a
/// request that doesn't fit saves nothing.
enum CustomDictionaryApproval {
    enum Outcome: Equatable, Sendable {
        /// `added` rules saved; `conflicts` left out because their words
        /// already have a different fix.
        case saved(added: Int, conflicts: Int)
        case full(String)
        case failed(String)
        /// The request expired or was answered elsewhere; nothing saved.
        case gone
    }

    static func add(
        _ request: CustomDictionaryRequest,
        commit: ((String) throws -> String?) throws -> String = { try CustomDictionaryPreferences.commit($0) }
    ) -> Outcome {
        add(request.entries, commit: commit)
    }

    /// The same transaction for rules that didn't come from an assistant's
    /// request (the transcript's Fix spelling popover).
    static func add(
        _ entries: [CustomDictionaryEntry],
        commit: ((String) throws -> String?) throws -> String = { try CustomDictionaryPreferences.commit($0) }
    ) -> Outcome {
        var outcome = Outcome.saved(added: 0, conflicts: 0)
        do {
            _ = try commit { current in
                let plan = CustomDictionaryMergePlan(requested: entries, existingRaw: current)
                if let problem = plan.capacityProblem {
                    outcome = .full(problem)
                    return nil
                }
                let conflicts = plan.outcomes.filter { $0.kind == .conflict }.count
                outcome = .saved(added: plan.toAdd.count, conflicts: conflicts)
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

extension CustomDictionaryOutsideChange {
    /// The merge for the "Edit as text" box: rules saved elsewhere are added
    /// to the typed text, and typed lines for words such a rule now covers
    /// give way to it (`conflicted` says so).
    func applied(toText text: String) -> (text: String, conflicted: Bool) {
        var lines = text.components(separatedBy: .newlines)
        var conflicted = false
        var appended: [String] = []
        for entry in added {
            let key = CustomDictionaryFormat.matchKey(entry.spoken)
            let matching = lines.indices.filter { index in
                CustomDictionaryFormat.entries(from: lines[index]).first.map { CustomDictionaryFormat.matchKey($0.spoken) } == key
            }
            if matching.contains(where: { CustomDictionaryFormat.entries(from: lines[$0]).first == entry }) {
                continue
            }
            if !matching.isEmpty {
                conflicted = true
                for index in matching.reversed() { lines.remove(at: index) }
            }
            appended.append(CustomDictionaryFormat.line(for: entry))
        }
        guard !appended.isEmpty else { return (text, false) }
        var merged = lines.joined(separator: "\n")
        if !merged.isEmpty, !merged.hasSuffix("\n") { merged += "\n" }
        return (merged + appended.joined(separator: "\n"), conflicted)
    }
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
