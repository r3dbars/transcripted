import Foundation
import MCP
import TranscriptedCaptureKit

// MARK: - add_dictionary_words
//
// Asks the user, through the Transcripted app, to add words to their custom
// dictionary. It never writes the dictionary: text in a transcript could have
// steered the assistant, and some hosts run tools without asking, so the
// checked rules are staged as a pending request and only the user's Add in
// the app writes them (`CustomDictionaryStore.requestApproval`). No edits, no
// deletes, no other data. Dictionary words are user content: telemetry skips
// this tool, nothing here logs, and a conflict never echoes the saved fix.

/// Where requests are staged and the dictionary is read: the app's, or a
/// reason not to (a test run without its own defaults domain).
typealias DictionaryLocationProvider = () -> CustomDictionaryLocation.Resolution

let liveDictionaryLocation: DictionaryLocationProvider = { CustomDictionaryLocation.resolve() }

/// The default for in-process dispatch (tests): no dictionary at all.
let noDictionaryLocation: DictionaryLocationProvider = {
    .refused("This server was started without access to the Transcripted dictionary.")
}

struct DictionaryWordReply: Codable, Equatable {
    let term: String
    let heard: String?
    let result: String
}

struct AddDictionaryWordsReply: Codable, Equatable {
    let pendingApproval: Int
    let alreadyPresent: Int
    let conflicts: Int
    let words: [DictionaryWordReply]
    let note: String

    enum CodingKeys: String, CodingKey {
        case conflicts, words, note
        case pendingApproval = "pending_approval"
        case alreadyPresent = "already_present"
    }
}

func handleAddDictionaryWords(
    params: CallTool.Parameters,
    location provider: DictionaryLocationProvider,
    now: Date = Date()
) throws -> CallTool.Result {
    let additions: [CustomDictionaryAddition]
    do {
        additions = try DictionaryWordArguments.additions(from: ToolArguments(params))
    } catch {
        return invalidInputResult(error)
    }

    let location: CustomDictionaryLocation
    switch provider() {
    case .location(let resolved):
        location = resolved
    case .refused(let reason):
        return textResult("Error: \(reason)", isError: true)
    }

    let report: CustomDictionaryAddReport
    do {
        report = try CustomDictionaryStore.requestApproval(additions, at: location, now: now)
    } catch let error as CustomDictionaryInputError {
        return invalidAgentCaptureQueryInputResult(error.message)
    }

    let pending = report.count(.pendingApproval)
    let conflicts = report.count(.conflict)
    var note = pending > 0
        ? "Nothing is saved yet. Transcripted shows the user a prompt listing these words with Add and Ignore; only Add saves them. If the app isn't open, it asks the next time it opens, and the request expires after \(CustomDictionaryStore.requestLifetimeDays) days. Tell the user to look for it. Once added, words apply from the next dictation or meeting."
        : "Nothing new to ask about."
    if conflicts > 0 {
        note += " A conflict means the dictionary already fixes that heard phrase differently; it was left as is. The user can change it under Corrections in Transcripted › Settings › Advanced."
    }
    let reply = AddDictionaryWordsReply(
        pendingApproval: pending,
        alreadyPresent: report.count(.alreadyPresent),
        conflicts: conflicts,
        words: report.results.map { DictionaryWordReply(term: $0.term, heard: $0.heard, result: $0.outcome.rawValue) },
        note: note
    )
    let json = try JSONEncoder.pretty.encode(reply)
    return textResult(String(data: json, encoding: .utf8) ?? "{}")
}

/// Reads `words`. The schema says a list of {term, heard?} objects; a bare
/// string in the list, one object, or the list sent as JSON text are
/// accepted too, since hosts send all of those.
enum DictionaryWordArguments {
    static let itemKeys: Set<String> = ["term", "heard"]

    static func additions(from arguments: ToolArguments) throws -> [CustomDictionaryAddition] {
        guard let value = arguments.values["words"] else {
            throw ToolInputError(#"Missing required parameter: words. Example: {"words":[{"term":"PostHog","heard":"post hog"}]}"#)
        }
        return try items(of: value).enumerated().map { position, item in
            try addition(from: item, position: position + 1)
        }
    }

    private static func items(of value: Value) throws -> [Value] {
        switch value {
        case .array(let items):
            return items
        case .object:
            return [value]
        case .string(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("["),
               let data = trimmed.data(using: .utf8),
               let decoded = try? JSONDecoder().decode([Value].self, from: data) {
                return decoded
            }
            return [value]
        default:
            throw ToolInputError(#"words must be a list like [{"term":"PostHog","heard":"post hog"}]."#)
        }
    }

    private static func addition(from item: Value, position: Int) throws -> CustomDictionaryAddition {
        switch item {
        case .string(let term):
            return CustomDictionaryAddition(term: term)
        case .object(let fields):
            let keys = fields.keys.filter { !ToolArguments.isHostAdded($0) }
            if let unknown = keys.filter({ !itemKeys.contains($0) }).sorted().first {
                throw ToolInputError(
                    "Word \(position): unknown key \"\(unknown)\". Each word takes term (the right spelling) and optional heard (what transcription wrote)."
                )
            }
            guard let term = try text(fields["term"], key: "term", position: position) else {
                throw ToolInputError("Word \(position): term is required.")
            }
            let heard = try text(fields["heard"], key: "heard", position: position)
            return CustomDictionaryAddition(term: term, heard: heard)
        default:
            throw ToolInputError("Word \(position) must be an object like {\"term\":\"PostHog\",\"heard\":\"post hog\"}.")
        }
    }

    private static func text(_ value: Value?, key: String, position: Int) throws -> String? {
        switch value {
        case nil, .null?:
            return nil
        case .string(let text)?:
            return text
        default:
            throw ToolInputError("Word \(position): \(key) must be text.")
        }
    }
}
