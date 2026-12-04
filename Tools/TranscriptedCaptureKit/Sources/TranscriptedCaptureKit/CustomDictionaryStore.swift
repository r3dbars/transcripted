import Foundation

// MARK: - Adding words to the app's custom dictionary
//
// The one writer in this kit. The MCP helper's `add_dictionary_words` and the
// CLI's `add-dictionary-words` both come through here, so the two can't
// disagree about what is valid or what "already there" means.
//
// It only ever appends lines to the dictionary preference: it never edits,
// reorders or removes a rule that is there. A heard phrase the dictionary
// already fixes to something else is reported as a conflict and left alone.
// Running the same call twice changes nothing the second time.
//
// The app reads the preference on every dictation and transcript, and macOS
// keeps one defaults domain coherent across processes, so a word added here
// applies to the next dictation or meeting without a restart. Tool writers
// serialize on a lock file. The app's Settings editor doesn't take that lock;
// instead it merges the stored rules into its rows before every save (and
// on the change notification), so its next keystroke keeps an agent's words.
//
// Nothing here logs. Dictionary words are user content.

/// One word to add: `term` is how it should be written; `heard` is what
/// transcription wrote instead, when that's known. A bare term also fixes
/// its own capitalization ("posthog" becomes "PostHog").
public struct CustomDictionaryAddition: Equatable, Sendable {
    public let term: String
    public let heard: String?

    public init(term: String, heard: String? = nil) {
        self.term = term
        self.heard = heard
    }
}

public enum CustomDictionaryAddOutcome: String, Codable, Sendable {
    /// Written now.
    case added
    /// The same rule was already in the dictionary.
    case alreadyPresent = "already_present"
    /// The heard phrase already has a different fix; nothing was changed.
    case conflict
}

public struct CustomDictionaryAddResult: Equatable, Sendable {
    /// Normalized: whitespace collapsed.
    public let term: String
    /// Normalized, or nil when the rule is the bare term.
    public let heard: String?
    public let outcome: CustomDictionaryAddOutcome
    /// For a conflict, what the dictionary already turns `heard` into.
    public let existingFix: String?

    public init(term: String, heard: String?, outcome: CustomDictionaryAddOutcome, existingFix: String?) {
        self.term = term
        self.heard = heard
        self.outcome = outcome
        self.existingFix = existingFix
    }
}

public struct CustomDictionaryAddReport: Equatable, Sendable {
    public let results: [CustomDictionaryAddResult]
    /// Rules in the dictionary after this call.
    public let entryCount: Int
    public let maxEntries: Int

    public init(results: [CustomDictionaryAddResult], entryCount: Int, maxEntries: Int) {
        self.results = results
        self.entryCount = entryCount
        self.maxEntries = maxEntries
    }

    public var addedCount: Int { results.filter { $0.outcome == .added }.count }
}

/// Bad input or a full dictionary. Nothing was written.
public struct CustomDictionaryInputError: Error, Equatable, LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// The write went through but reading it back did not show the words, after
/// retries. The caller should say so rather than claim success.
public struct CustomDictionaryWriteError: Error, Equatable, LocalizedError {
    public let message: String
    public var errorDescription: String? { message }
}

/// Where the dictionary preference lives. The real one is the app's defaults
/// domain; tests use an in-memory one or a throwaway domain.
public protocol CustomDictionaryStorage: AnyObject {
    /// A short name for the lock file; stable per storage.
    var lockName: String { get }
    /// Where writers to this storage meet on a lock file; nil for no lock.
    var lockDirectory: URL? { get }
    func readRawText() -> String
    func writeRawText(_ rawText: String)
}

/// The app's defaults domain (or another one named by
/// `TRANSCRIPTED_APP_DEFAULTS_DOMAIN`, for harnesses that must never touch
/// the real preference).
public final class AppDefaultsDictionaryStorage: CustomDictionaryStorage, @unchecked Sendable {
    /// The shipping app's bundle identifier, which names its defaults domain.
    public static let appDomain = "com.justinbetker.draft"
    public static let domainEnvironmentKey = "TRANSCRIPTED_APP_DEFAULTS_DOMAIN"

    public let domain: String
    private let defaults: UserDefaults

    /// nil for a domain UserDefaults refuses, or one that isn't a plain
    /// reverse-DNS name (it also names the lock file).
    public init?(domain: String) {
        guard Self.isPlainDomain(domain), let defaults = UserDefaults(suiteName: domain) else { return nil }
        self.domain = domain
        self.defaults = defaults
    }

    /// Overrides that mean "a test or lab library, not the user's". With any
    /// of them set and no domain override, the real dictionary is off limits.
    public static let harnessEnvironmentKeys = [
        "TRANSCRIPTED_DATA_DIR", "TRANSCRIPTED_MEETINGS_DIR", "TRANSCRIPTED_DICTATIONS_DIR",
        "TRANSCRIPTED_WRITING_DIR", "TRANSCRIPTED_INDEX_DIR", "TRANSCRIPTED_SUPPORT_ROOT",
    ]

    public enum Resolution {
        case storage(CustomDictionaryStorage)
        /// Why there's no storage, for the caller to show.
        case refused(String)
    }

    /// The environment's override, else the app's domain. An override that
    /// isn't a plain domain is refused rather than falling back to the real
    /// one, and so is a process pointed at a test library without one.
    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Resolution {
        let override = environment[domainEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if override.isEmpty {
            if let key = harnessEnvironmentKeys.first(where: { !(environment[$0] ?? "").isEmpty }) {
                return .refused(
                    "\(key) points this tool at another capture library, so it won't write the app's real dictionary. Set \(domainEnvironmentKey) to a test defaults domain to write there."
                )
            }
            guard let storage = AppDefaultsDictionaryStorage(domain: appDomain) else {
                return .refused("The Transcripted preferences could not be opened.")
            }
            return .storage(storage)
        }
        guard let storage = AppDefaultsDictionaryStorage(domain: override) else {
            return .refused("\(domainEnvironmentKey) must be a reverse-DNS defaults domain such as com.example.test.")
        }
        return .storage(storage)
    }

    public var lockName: String { domain }

    /// The app's Application Support folder for the real domain, so every
    /// tool process finds the same lock whatever its TMPDIR; the temp folder
    /// for a test domain, so harnesses never write the real folder.
    public var lockDirectory: URL? {
        guard domain == Self.appDomain else { return FileManager.default.temporaryDirectory }
        let support = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Transcripted", isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: support.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return FileManager.default.temporaryDirectory
        }
        return support
    }

    public func readRawText() -> String {
        defaults.string(forKey: CustomDictionaryFormat.preferenceKey) ?? ""
    }

    public func writeRawText(_ rawText: String) {
        defaults.set(rawText, forKey: CustomDictionaryFormat.preferenceKey)
    }

    static func isPlainDomain(_ domain: String) -> Bool {
        guard !domain.isEmpty, domain.count <= 200, domain.contains("."),
              !domain.hasPrefix("."), !domain.contains("..") else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")
        return domain.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}

public enum CustomDictionaryStore {
    public static let maxAdditionsPerCall = 20
    public static let maxTermLength = 60
    public static var maxEntries: Int { CustomDictionaryFormat.maxEntries }

    /// Adds `additions` to the dictionary in `storage`. All or nothing for
    /// bad input and a full dictionary (throws `CustomDictionaryInputError`,
    /// writes nothing); otherwise each word is `added`, `already_present` or
    /// `conflict`.
    public static func add(
        _ additions: [CustomDictionaryAddition],
        to storage: CustomDictionaryStorage
    ) throws -> CustomDictionaryAddReport {
        try add(additions, to: storage, lockDirectory: storage.lockDirectory)
    }

    /// Same, with an explicit lock folder (nil: no lock).
    public static func add(
        _ additions: [CustomDictionaryAddition],
        to storage: CustomDictionaryStorage,
        lockDirectory: URL?
    ) throws -> CustomDictionaryAddReport {
        let requested = try validated(additions)
        return try withLock(named: storage.lockName, in: lockDirectory) {
            try merge(requested, into: storage)
        }
    }

    // MARK: Validation

    /// Normalized rules in request order, duplicates folded. Throws on the
    /// first problem, naming the word and the fix.
    static func validated(_ additions: [CustomDictionaryAddition]) throws -> [CustomDictionaryEntry] {
        guard !additions.isEmpty else {
            throw CustomDictionaryInputError("Send at least one word: {\"words\":[{\"term\":\"PostHog\"}]}.")
        }
        guard additions.count <= maxAdditionsPerCall else {
            throw CustomDictionaryInputError(
                "Too many words in one call (\(additions.count)). Send at most \(maxAdditionsPerCall) at a time."
            )
        }

        var entries: [CustomDictionaryEntry] = []
        var byKey: [String: CustomDictionaryEntry] = [:]
        for (position, addition) in additions.enumerated() {
            let label = "Word \(position + 1)"
            let term = try checkedPhrase(addition.term, field: "term", label: label)
            var spoken = term
            if let rawHeard = addition.heard,
               !rawHeard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let heard = try checkedPhrase(rawHeard, field: "heard", label: label)
                // Same words in other capitals: the bare term already fixes it.
                if CustomDictionaryFormat.matchKey(heard) != CustomDictionaryFormat.matchKey(term) {
                    spoken = heard
                }
            }
            if isOnlyCommonWords(spoken) {
                let field = spoken == term ? "term" : "heard"
                throw CustomDictionaryInputError(
                    "\(label): \"\(spoken)\" is only common words, so as a \(field) it would rewrite ordinary speech everywhere. Use the distinctive word or phrase."
                )
            }

            let entry = CustomDictionaryEntry(spoken: spoken, replacement: term)
            let key = CustomDictionaryFormat.matchKey(spoken)
            if let earlier = byKey[key] {
                guard earlier.replacement == entry.replacement else {
                    throw CustomDictionaryInputError(
                        "\(label): \"\(spoken)\" appears twice with different terms (\"\(earlier.replacement)\" and \"\(entry.replacement)\"). Send one."
                    )
                }
                continue
            }
            byKey[key] = entry
            entries.append(entry)
        }
        return entries
    }

    private static func checkedPhrase(_ raw: String, field: String, label: String) throws -> String {
        if raw.unicodeScalars.contains(where: { CharacterSet.newlines.contains($0) }) {
            throw CustomDictionaryInputError("\(label): \(field) must be one line.")
        }
        let phrase = CustomDictionaryFormat.normalizedTerm(raw)
        guard !phrase.isEmpty else {
            throw CustomDictionaryInputError("\(label): \(field) is empty.")
        }
        guard phrase.count <= maxTermLength else {
            throw CustomDictionaryInputError(
                "\(label): \(field) is \(phrase.count) characters; the limit is \(maxTermLength). Send the word or short phrase only."
            )
        }
        if phrase.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            throw CustomDictionaryInputError("\(label): \(field) has control characters.")
        }
        if let delimiter = CustomDictionaryFormat.delimiters.first(where: { phrase.contains($0) }) {
            throw CustomDictionaryInputError(
                "\(label): \(field) can't contain \"\(delimiter)\". Put what was heard in heard and the right spelling in term."
            )
        }
        if CustomDictionaryFormat.bulletPrefixes.contains(where: { phrase.hasPrefix($0.trimmingCharacters(in: .whitespaces)) }) {
            throw CustomDictionaryInputError("\(label): \(field) can't start with a list marker (-, *, •).")
        }
        guard phrase.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else {
            throw CustomDictionaryInputError("\(label): \(field) needs at least one letter or digit.")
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

    // MARK: Merge and write

    private static let writeAttempts = 3

    private static func merge(
        _ requested: [CustomDictionaryEntry],
        into storage: CustomDictionaryStorage
    ) throws -> CustomDictionaryAddReport {
        for _ in 0..<writeAttempts {
            let raw = storage.readRawText()
            let existing = CustomDictionaryFormat.entries(from: raw)
            var existingByKey: [String: CustomDictionaryEntry] = [:]
            for entry in existing { existingByKey[CustomDictionaryFormat.matchKey(entry.spoken)] = entry }

            var results: [CustomDictionaryAddResult] = []
            var toAdd: [CustomDictionaryEntry] = []
            for entry in requested {
                let heard = entry.spoken == entry.replacement ? nil : entry.spoken
                if let current = existingByKey[CustomDictionaryFormat.matchKey(entry.spoken)] {
                    let same = current.replacement == entry.replacement
                    results.append(CustomDictionaryAddResult(
                        term: entry.replacement,
                        heard: heard,
                        outcome: same ? .alreadyPresent : .conflict,
                        existingFix: same ? nil : current.replacement
                    ))
                } else {
                    toAdd.append(entry)
                    results.append(CustomDictionaryAddResult(term: entry.replacement, heard: heard, outcome: .added, existingFix: nil))
                }
            }

            guard !toAdd.isEmpty else {
                return CustomDictionaryAddReport(results: results, entryCount: existing.count, maxEntries: maxEntries)
            }
            guard existing.count + toAdd.count <= maxEntries else {
                throw CustomDictionaryInputError(
                    "The dictionary has \(existing.count) of \(maxEntries) rules, so \(toAdd.count) new ones don't fit. Nothing was added. The user can remove old rules in Transcripted › Settings › General."
                )
            }

            let lines = toAdd.map(CustomDictionaryFormat.line(for:)).joined(separator: "\n")
            let separator = raw.isEmpty || raw.hasSuffix("\n") ? "" : "\n"
            let updated = raw + separator + lines
            guard updated.count <= CustomDictionaryFormat.maxRawTextLength else {
                throw CustomDictionaryInputError(
                    "The dictionary text is near its \(CustomDictionaryFormat.maxRawTextLength)-character limit, so these words don't fit. Nothing was added. The user can remove old rules in Transcripted › Settings › General."
                )
            }

            storage.writeRawText(updated)

            // Read back: the words count as added only if the stored text now
            // parses to them. This catches a writer that shares this
            // process's view of the domain; the Settings editor is covered by
            // its merge-before-save, not by this check.
            let after = Set(CustomDictionaryFormat.entries(from: storage.readRawText()))
            if toAdd.allSatisfy(after.contains) {
                return CustomDictionaryAddReport(results: results, entryCount: after.count, maxEntries: maxEntries)
            }
        }
        throw CustomDictionaryWriteError(
            message: "The dictionary kept changing while the words were saved, and they are not in it. Try again in a moment."
        )
    }

    // MARK: Lock

    /// Serializes tool writers (several MCP helpers, the CLI) on one lock file
    /// named after the storage. nil directory: no lock (tests).
    private static func withLock<T>(named name: String, in directory: URL?, _ body: () throws -> T) throws -> T {
        guard let directory else { return try body() }
        let safeName = name.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "_" }
        let url = directory.appendingPathComponent("transcripted-dictionary-\(String(safeName)).lock", isDirectory: false)
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return try body() }
        defer { close(fd) }
        flock(fd, LOCK_EX)
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
}
