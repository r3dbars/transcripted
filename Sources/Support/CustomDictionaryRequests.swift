// CustomDictionaryRequests.swift
//
// SYNCED COPY — byte-identical in Sources/Support/ (the app) and
// Tools/TranscriptedCaptureKit/Sources/TranscriptedCaptureKit/ (the MCP
// helper). `scripts/dev/check-synced-copies.py` enforces it.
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

    /// Stages `entries` and returns the request id. The same rules as a
    /// request already waiting return that request instead of a new one.
    static func stage(
        _ entries: [CustomDictionaryEntry],
        in folder: URL,
        now: Date = Date()
    ) throws -> String {
        let rules = entries.map { CustomDictionaryRequest.Rule(heard: $0.spoken, term: $0.replacement) }
        let waiting = pending(in: folder, now: now)
        if let same = waiting.first(where: { $0.rules == rules }) {
            return same.id
        }
        guard waiting.count < maxPending else {
            throw CustomDictionaryInputProblem(
                "\(waiting.count) requests are already waiting for the user in Transcripted. Ask them to answer those first."
            )
        }

        try ensureFolder(folder)
        let request = CustomDictionaryRequest(
            version: CustomDictionaryRequest.currentVersion,
            id: UUID().uuidString,
            createdAt: now,
            rules: rules
        )
        let data = try encoder.encode(request)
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

    /// Requests still waiting, oldest first. Expired, unreadable and invalid
    /// files are removed on the way.
    static func pending(in folder: URL, now: Date = Date()) -> [CustomDictionaryRequest] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        var requests: [CustomDictionaryRequest] = []
        for name in names where name.hasSuffix(".json") {
            let url = folder.appendingPathComponent(name, isDirectory: false)
            guard let request = load(url),
                  "\(request.id).json" == name,
                  now.timeIntervalSince(request.createdAt) < lifetime,
                  request.createdAt.timeIntervalSince(now) < 60 * 60 else {
                try? FileManager.default.removeItem(at: url)
                continue
            }
            requests.append(request)
        }
        return requests.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    /// Removes the request (after Add or Ignore). A missing one is fine.
    static func remove(id: String, in folder: URL) {
        guard UUID(uuidString: id) != nil else { return }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("\(id).json", isDirectory: false))
    }

    private static func load(_ url: URL) -> CustomDictionaryRequest? {
        var status = stat()
        guard lstat(url.path, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG, status.st_size < 64 * 1024,
              let data = FileManager.default.contents(atPath: url.path),
              let request = try? decoder.decode(CustomDictionaryRequest.self, from: data),
              request.version == CustomDictionaryRequest.currentVersion,
              UUID(uuidString: request.id) != nil,
              isValid(request.rules) else {
            return nil
        }
        return request
    }

    /// The rules must be exactly what the validator would have produced, so
    /// a hand-edited file can't smuggle in something the tool would refuse.
    private static func isValid(_ rules: [CustomDictionaryRequest.Rule]) -> Bool {
        let words = rules.map { (term: $0.term, heard: $0.heard == $0.term ? nil : Optional($0.heard)) }
        guard let checked = try? CustomDictionaryValidation.validated(words) else { return false }
        return checked.map { CustomDictionaryRequest.Rule(heard: $0.spoken, term: $0.replacement) } == rules
    }

    private static func ensureFolder(_ folder: URL) throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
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
