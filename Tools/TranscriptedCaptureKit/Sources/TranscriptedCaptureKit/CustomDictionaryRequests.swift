// CustomDictionaryRequests.swift
//
// Shared source: the app build compiles this same file into its own module
// (scripts/entrypoints/lib/swiftc-app-args.sh), and the MCP helper and the
// CLI get it through TranscriptedCaptureKit. There is one copy.
//
// Words an AI assistant asks to add through the MCP helper are never written
// straight to the dictionary: text in a transcript could have steered the
// assistant, and some hosts run tools without asking. The helper stages the
// exact, checked rules as one request file in `dictionary-requests/` under
// the app's Application Support folder. The app lists them in a small
// prompt ("Add N words from your AI assistant?") and only Add writes them.
// Ignore deletes the request; a request nobody answers expires after 7 days.
//
// One JSON file per request, named `<UUID>.json`, written atomically and
// owner-only. Anything else in the folder, or a file that doesn't parse or
// check out, is ignored and removed. Pure Foundation.

import Foundation

struct CustomDictionaryRequest: Codable, Equatable, Sendable {
    struct Rule: Codable, Equatable, Sendable {
        let heard: String
        let term: String
    }

    static let currentVersion = 1

    let version: Int
    let id: String
    let createdAt: Date
    let rules: [Rule]

    var entries: [CustomDictionaryEntry] {
        rules.map { CustomDictionaryEntry(spoken: $0.heard, replacement: $0.term) }
    }
}

enum CustomDictionaryRequestInbox {
    static let folderName = "dictionary-requests"
    static let lifetime: TimeInterval = 7 * 24 * 60 * 60
    /// More than this many waiting and new ones are refused, so a looping
    /// assistant can't bury the user in prompts.
    static let maxPending = 10
    /// The reader's limit; staging refuses anything bigger, so a request it
    /// acknowledged is never one the app throws away.
    static let maxFileBytes = 64 * 1024
    private static let stageLockName = ".stage.lock"

    /// Stages `entries` and returns the request id. The same rules as a
    /// request already waiting return that request instead of a new one.
    /// Staging is locked, so two helpers can't both slip past the dedupe or
    /// the cap.
    static func stage(
        _ entries: [CustomDictionaryEntry],
        in folder: URL,
        now: Date = Date()
    ) throws -> String {
        let rules = entries.map { CustomDictionaryRequest.Rule(heard: $0.spoken, term: $0.replacement) }
        try ensureFolder(folder)
        let lockURL = folder.appendingPathComponent(stageLockName, isDirectory: false)
        do {
            return try CustomDictionaryTransaction.withLock(at: lockURL, timeout: 5) {
                try stageLocked(rules, in: folder, now: now)
            }
        } catch let error as CustomDictionaryTransactionError {
            throw CustomDictionaryInputProblem(error.message)
        }
    }

    private static func stageLocked(
        _ rules: [CustomDictionaryRequest.Rule],
        in folder: URL,
        now: Date
    ) throws -> String {
        let waiting = pending(in: folder, now: now)
        if let same = waiting.first(where: { $0.rules == rules }) {
            return same.id
        }
        guard waiting.count < maxPending else {
            throw CustomDictionaryInputProblem(
                "\(waiting.count) requests are already waiting for the user in Transcripted. Ask them to answer those first."
            )
        }

        let request = CustomDictionaryRequest(
            version: CustomDictionaryRequest.currentVersion,
            id: UUID().uuidString,
            createdAt: now,
            rules: rules
        )
        let data = try encoder.encode(request)
        guard data.count < maxFileBytes else {
            throw CustomDictionaryInputProblem("These words are too large to save for the user to review. Send fewer at a time.")
        }
        let destination = folder.appendingPathComponent("\(request.id).json", isDirectory: false)
        let temporary = folder.appendingPathComponent(".\(request.id).tmp", isDirectory: false)
        guard FileManager.default.createFile(
            atPath: temporary.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw CustomDictionaryInputProblem("The request couldn't be saved for the user to review.")
        }
        guard rename(temporary.path, destination.path) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            throw CustomDictionaryInputProblem("The request couldn't be saved for the user to review.")
        }
        return request.id
    }

    /// Requests still waiting, oldest first. Only files named
    /// `<UUID>.json` are looked at: expired, unreadable and invalid ones are
    /// removed, a newer helper's version is left alone, and anything else in
    /// the folder is never touched (stray `.<UUID>.tmp` files from a crashed
    /// stage are cleared after an hour). A folder that is a symlink holds no
    /// requests.
    static func pending(in folder: URL, now: Date = Date()) -> [CustomDictionaryRequest] {
        guard isRealFolder(folder),
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        var requests: [CustomDictionaryRequest] = []
        for name in names {
            if name.hasPrefix("."), name.hasSuffix(".tmp"),
               UUID(uuidString: String(name.dropFirst().dropLast(4))) != nil {
                let url = folder.appendingPathComponent(name, isDirectory: false)
                if let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
                   now.timeIntervalSince(modified) > 60 * 60 {
                    try? FileManager.default.removeItem(at: url)
                }
                continue
            }
            guard name.hasSuffix(".json"), let id = UUID(uuidString: String(name.dropLast(5))) else { continue }
            let url = folder.appendingPathComponent(name, isDirectory: false)
            switch load(url) {
            case .newerVersion:
                continue
            case .invalid:
                try? FileManager.default.removeItem(at: url)
            case .valid(let request):
                guard request.id == id.uuidString,
                      now.timeIntervalSince(request.createdAt) < lifetime,
                      request.createdAt.timeIntervalSince(now) < 60 * 60 else {
                    try? FileManager.default.removeItem(at: url)
                    continue
                }
                requests.append(request)
            }
        }
        return requests.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    /// True when the request is still waiting and not expired (checked again
    /// when the user presses Add, since a card can sit on screen a while).
    static func isWaiting(id: String, in folder: URL, now: Date = Date()) -> Bool {
        pending(in: folder, now: now).contains { $0.id == id }
    }

    /// Removes the request (after Add or Ignore). A missing one is fine.
    static func remove(id: String, in folder: URL) {
        guard let uuid = UUID(uuidString: id), isRealFolder(folder) else { return }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("\(uuid.uuidString).json", isDirectory: false))
    }

    private enum Loaded {
        case valid(CustomDictionaryRequest)
        case newerVersion
        case invalid
    }

    private struct VersionOnly: Decodable { let version: Int }

    private static func load(_ url: URL) -> Loaded {
        var status = stat()
        guard lstat(url.path, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG,
              status.st_size < maxFileBytes,
              let data = FileManager.default.contents(atPath: url.path) else {
            return .invalid
        }
        if let version = try? decoder.decode(VersionOnly.self, from: data).version,
           version > CustomDictionaryRequest.currentVersion {
            return .newerVersion
        }
        guard let request = try? decoder.decode(CustomDictionaryRequest.self, from: data),
              request.version == CustomDictionaryRequest.currentVersion,
              UUID(uuidString: request.id) != nil,
              isValid(request.rules) else {
            return .invalid
        }
        return .valid(request)
    }

    /// The rules must be exactly what the validator would have produced, so
    /// a hand-edited file can't smuggle in something the tool would refuse.
    private static func isValid(_ rules: [CustomDictionaryRequest.Rule]) -> Bool {
        let words = rules.map { (term: $0.term, heard: $0.heard == $0.term ? nil : Optional($0.heard)) }
        guard let checked = try? CustomDictionaryValidation.validated(words) else { return false }
        return checked.map { CustomDictionaryRequest.Rule(heard: $0.spoken, term: $0.replacement) } == rules
    }

    /// A directory, not a symlink to one.
    private static func isRealFolder(_ folder: URL) -> Bool {
        var status = stat()
        return lstat(folder.path, &status) == 0 && (status.st_mode & S_IFMT) == S_IFDIR
    }

    private static func ensureFolder(_ folder: URL) throws {
        var status = stat()
        if lstat(folder.path, &status) == 0 {
            guard (status.st_mode & S_IFMT) == S_IFDIR else {
                throw CustomDictionaryInputProblem("The request couldn't be saved for the user to review.")
            }
            return
        }
        do {
            try FileManager.default.createDirectory(
                at: folder,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw CustomDictionaryInputProblem("The request couldn't be saved for the user to review.")
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()
}
