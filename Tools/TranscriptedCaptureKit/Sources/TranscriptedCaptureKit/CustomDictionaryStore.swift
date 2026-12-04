import Foundation

// MARK: - Adding words to the app's custom dictionary
//
// Two callers, two paths, one set of rules (CustomDictionaryFormat.swift,
// a synced copy of the app's):
//
// - The CLI's `add-dictionary-words` is the user at their own terminal, so it
//   writes directly: one CustomDictionaryTransaction (shared lock, fresh read,
//   append, read back), the same one the app's Settings and approval prompt
//   use.
// - The MCP helper's `add_dictionary_words` never writes the dictionary. It
//   stages the checked rules as a pending request (CustomDictionaryRequests
//   .swift) and the app asks the user; only their Add writes.
//
// Both only ever append. A rule already there is `already_present`; a heard
// phrase that transcription would match to a different fix is `conflict`,
// and the existing fix is never reported back. Nothing here logs: dictionary
// words are user content.

public struct CustomDictionaryAddition: Equatable, Sendable {
    /// How the word should be written.
    public let term: String
    /// What transcription wrote instead, when known.
    public let heard: String?

    public init(term: String, heard: String? = nil) {
        self.term = term
        self.heard = heard
    }
}

public enum CustomDictionaryAddOutcome: String, Codable, Sendable {
    /// Written now (CLI).
    case added
    /// Waiting for the user's Add in Transcripted (MCP).
    case pendingApproval = "pending_approval"
    /// The same rule is already in the dictionary.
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

    public init(term: String, heard: String?, outcome: CustomDictionaryAddOutcome) {
        self.term = term
        self.heard = heard
        self.outcome = outcome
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

    public func count(_ outcome: CustomDictionaryAddOutcome) -> Int {
        results.filter { $0.outcome == outcome }.count
    }
}

/// Bad input or a full dictionary. Nothing was written or staged.
public struct CustomDictionaryInputError: Error, Equatable, LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// The lock couldn't be taken or the write didn't read back. Say so; never
/// claim the words were saved.
public struct CustomDictionaryWriteError: Error, Equatable, LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Where this process finds the dictionary: a defaults domain plus the
/// support folder that holds the lock file and the request inbox. The real
/// domain always pairs with the real folder, and a test domain never does,
/// so a harness can't reach the user's dictionary or put a request in front
/// of their running app.
public final class CustomDictionaryLocation: @unchecked Sendable {
    /// The shipping app's bundle identifier, which names its defaults domain.
    public static let appDomain = "com.justinbetker.draft"
    public static let domainEnvironmentKey = "TRANSCRIPTED_APP_DEFAULTS_DOMAIN"
    /// Every override domain must start with this, so no spelling of the
    /// app's domain (defaults domains ignore case on a normal Mac disk) can
    /// pass as a test one.
    public static let testDomainPrefix = "test."

    /// Any of these means "a test, lab or harness run, not the user's". The
    /// launch harness keys mirror the app's AutomatedLaunchEnvironment.
    public static let harnessEnvironmentKeys = [
        "TRANSCRIPTED_DATA_DIR", "TRANSCRIPTED_MEETINGS_DIR", "TRANSCRIPTED_DICTATIONS_DIR",
        "TRANSCRIPTED_WRITING_DIR", "TRANSCRIPTED_INDEX_DIR", "TRANSCRIPTED_SUPPORT_ROOT",
        "TRANSCRIPTED_CONTAINER_DIR", "TRANSCRIPTED_AUTOMATED_HARNESS",
        "TRANSCRIPTED_LAUNCH_UI_SMOKE_REPORT", "TRANSCRIPTED_FIRST_RUN_RELIABILITY_REPORT",
    ]

    public let domain: String
    public let supportFolder: URL
    let defaults: UserDefaults

    public var lockURL: URL { supportFolder.appendingPathComponent(CustomDictionaryLockFile.name, isDirectory: false) }
    public var inboxURL: URL { supportFolder.appendingPathComponent(CustomDictionaryRequestInbox.folderName, isDirectory: true) }

    /// nil for a domain UserDefaults refuses or that isn't a plain
    /// reverse-DNS name.
    public init?(domain: String, supportFolder: URL) {
        guard Self.isPlainDomain(domain), let defaults = UserDefaults(suiteName: domain) else { return nil }
        self.domain = domain
        self.supportFolder = supportFolder
        self.defaults = defaults
    }

    public enum Resolution {
        case location(CustomDictionaryLocation)
        /// Why there's no location, for the caller to show.
        case refused(String)
    }

    /// The app's domain and Application Support folder for a normal run.
    /// In a harness run (any `harnessEnvironmentKeys` set) only a test domain
    /// named by `TRANSCRIPTED_APP_DEFAULTS_DOMAIN` is allowed; the app's
    /// domain is refused however it was chosen or spelled. An override must
    /// start with `test.`.
    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Resolution {
        func value(_ key: String) -> String {
            environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        let harnessKey = harnessEnvironmentKeys.first { !value($0).isEmpty }
        let override = value(domainEnvironmentKey)
        if !override.isEmpty, !override.lowercased().hasPrefix(testDomainPrefix) {
            return .refused("\(domainEnvironmentKey) must name a test defaults domain starting with \"\(testDomainPrefix)\", such as test.example.dictionary.")
        }
        let domain = override.isEmpty ? appDomain : override

        if domain.lowercased() == appDomain.lowercased() {
            if let harnessKey {
                return .refused(
                    "\(harnessKey) is set, so this is a test run and it won't touch the app's real dictionary. Set \(domainEnvironmentKey) to a test defaults domain such as test.example.dictionary."
                )
            }
            let folder = homeDirectory.appendingPathComponent("Library/Application Support/Transcripted", isDirectory: true)
            guard let location = CustomDictionaryLocation(domain: domain, supportFolder: folder) else {
                return .refused("The Transcripted preferences couldn't be opened.")
            }
            return .location(location)
        }

        guard isPlainDomain(domain) else {
            return .refused("\(domainEnvironmentKey) must be a reverse-DNS defaults domain such as test.example.dictionary.")
        }
        // A test domain never pairs with the real folder: the running app
        // watches that inbox and would commit into the real dictionary.
        let folder: URL
        if !value("TRANSCRIPTED_SUPPORT_ROOT").isEmpty {
            folder = URL(fileURLWithPath: (value("TRANSCRIPTED_SUPPORT_ROOT") as NSString).expandingTildeInPath, isDirectory: true)
        } else if value("TRANSCRIPTED_CONTAINER_DIR").hasPrefix("/") {
            // The app roots its whole Application Support folder here.
            folder = URL(fileURLWithPath: value("TRANSCRIPTED_CONTAINER_DIR"), isDirectory: true)
        } else {
            folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("transcripted-dictionary-\(domain)", isDirectory: true)
        }
        let real = homeDirectory.appendingPathComponent("Library/Application Support/Transcripted", isDirectory: true)
        guard folder.standardizedFileURL.resolvingSymlinksInPath().path != real.standardizedFileURL.resolvingSymlinksInPath().path else {
            return .refused("A test defaults domain can't use the app's real Application Support folder.")
        }
        guard let location = CustomDictionaryLocation(domain: domain, supportFolder: folder) else {
            return .refused("\(domainEnvironmentKey) must be a reverse-DNS defaults domain such as test.example.dictionary.")
        }
        return .location(location)
    }

    /// The saved text, re-read from cfprefsd (not this process's cache).
    func freshRawText() -> String {
        CFPreferencesAppSynchronize(domain as CFString)
        return defaults.string(forKey: CustomDictionaryFormat.preferenceKey) ?? ""
    }

    static func isPlainDomain(_ domain: String) -> Bool {
        guard !domain.isEmpty, domain.count <= 200, domain.contains("."),
              !domain.hasPrefix("."), !domain.contains("..") else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")
        return domain.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}

public enum CustomDictionaryStore {
    public static var maxAdditionsPerCall: Int { CustomDictionaryValidation.maxAdditionsPerCall }
    public static var maxTermLength: Int { CustomDictionaryValidation.maxTermLength }
    public static var maxEntries: Int { CustomDictionaryFormat.maxEntries }
    public static var requestLifetimeDays: Int { Int(CustomDictionaryRequestInbox.lifetime / 86_400) }

    /// The CLI path: writes now, in one transaction.
    public static func add(
        _ additions: [CustomDictionaryAddition],
        at location: CustomDictionaryLocation
    ) throws -> CustomDictionaryAddReport {
        let requested = try validated(additions)
        var plan: CustomDictionaryMergePlan?
        let saved: String
        do {
            saved = try CustomDictionaryTransaction.run(
                defaults: location.defaults,
                domain: location.domain,
                lockURL: location.lockURL
            ) { current in
                let merge = CustomDictionaryMergePlan(requested: requested, existingRaw: current)
                plan = merge
                if let problem = merge.capacityProblem { throw CustomDictionaryInputError(problem) }
                return merge.updatedRaw
            }
        } catch let error as CustomDictionaryTransactionError {
            throw CustomDictionaryWriteError(error.message)
        }
        guard let plan else { throw CustomDictionaryWriteError("The dictionary couldn't be read.") }
        return report(plan, outcomeForNew: .added, saved: saved)
    }

    /// The MCP path: checks the words against the dictionary as it is and
    /// stages the new ones for the user's approval. Writes no rule.
    public static func requestApproval(
        _ additions: [CustomDictionaryAddition],
        at location: CustomDictionaryLocation,
        now: Date = Date()
    ) throws -> CustomDictionaryAddReport {
        let requested = try validated(additions)
        let current = location.freshRawText()
        let plan = CustomDictionaryMergePlan(requested: requested, existingRaw: current)
        if let problem = plan.capacityProblem { throw CustomDictionaryInputError(problem) }
        if !plan.toAdd.isEmpty {
            do {
                _ = try CustomDictionaryRequestInbox.stage(plan.toAdd, in: location.inboxURL, now: now)
            } catch let problem as CustomDictionaryInputProblem {
                throw CustomDictionaryInputError(problem.message)
            }
        }
        return report(plan, outcomeForNew: .pendingApproval, saved: current)
    }

    private static func validated(_ additions: [CustomDictionaryAddition]) throws -> [CustomDictionaryEntry] {
        do {
            return try CustomDictionaryValidation.validated(additions.map { (term: $0.term, heard: $0.heard) })
        } catch let problem as CustomDictionaryInputProblem {
            throw CustomDictionaryInputError(problem.message)
        }
    }

    private static func report(
        _ plan: CustomDictionaryMergePlan,
        outcomeForNew: CustomDictionaryAddOutcome,
        saved: String
    ) -> CustomDictionaryAddReport {
        let results = plan.outcomes.map { item -> CustomDictionaryAddResult in
            let heard = item.entry.spoken == item.entry.replacement ? nil : item.entry.spoken
            let outcome: CustomDictionaryAddOutcome
            switch item.kind {
            case .added: outcome = outcomeForNew
            case .alreadyPresent: outcome = .alreadyPresent
            case .conflict: outcome = .conflict
            }
            return CustomDictionaryAddResult(term: item.entry.replacement, heard: heard, outcome: outcome)
        }
        return CustomDictionaryAddReport(
            results: results,
            entryCount: CustomDictionaryFormat.entries(from: saved).count,
            maxEntries: maxEntries
        )
    }
}
