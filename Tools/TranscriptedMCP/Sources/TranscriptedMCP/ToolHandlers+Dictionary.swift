import Foundation
import MCP
import TranscriptedCaptureKit

// MARK: - add_dictionary_words
//
// The server's only write. It appends words to the app's custom dictionary
// through `CustomDictionaryStore` (validation, idempotent merge, lock, read
// back) and nothing else: no edits, no deletes, no other data. Dictionary
// words are user content, so this tool is not tracked by telemetry and
// nothing here logs.

/// Where `add_dictionary_words` writes: the app's preference, or a reason it
/// won't (a test library without its own defaults domain).
typealias DictionaryStorageProvider = () -> AppDefaultsDictionaryStorage.Resolution

let liveDictionaryStorage: DictionaryStorageProvider = { AppDefaultsDictionaryStorage.resolve() }

/// The default for in-process dispatch (tests): no dictionary at all.
let noDictionaryStorage: DictionaryStorageProvider = {
    .refused("This server was started without access to the Transcripted dictionary.")
}

struct DictionaryWordReply: Codable, Equatable {
    let term: String
    let heard: String?
    let result: String
    let existingFix: String?

    enum CodingKeys: String, CodingKey {
        case term, heard, result
        case existingFix = "existing_fix"
    }
}

struct AddDictionaryWordsReply: Codable, Equatable {
    let added: Int
    let alreadyPresent: Int
    let conflicts: Int
    let words: [DictionaryWordReply]
    let dictionaryRules: Int
    let maxRules: Int
    let note: String

    enum CodingKeys: String, CodingKey {
        case added, conflicts, words, note
        case alreadyPresent = "already_present"
        case dictionaryRules = "dictionary_rules"
        case maxRules = "max_rules"
    }
}

func handleAddDictionaryWords(
    params: CallTool.Parameters,
    storage provider: DictionaryStorageProvider
) throws -> CallTool.Result {
    let additions: [CustomDictionaryAddition]
    do {
        additions = try DictionaryWordArguments.additions(from: ToolArguments(params))
    } catch {
        return invalidInputResult(error)
    }

    let storage: CustomDictionaryStorage
    switch provider() {
    case .storage(let resolved):
        storage = resolved
    case .refused(let reason):
        return textResult("Error: \(reason)", isError: true)
    }

    let report: CustomDictionaryAddReport
    do {
        report = try CustomDictionaryStore.add(additions, to: storage)
    } catch let error as CustomDictionaryInputError {
        return invalidAgentCaptureQueryInputResult(error.message)
    } catch let error as CustomDictionaryWriteError {
        return textResult("Error: \(error.message)", isError: true)
    }

    let conflicts = report.results.filter { $0.outcome == .conflict }.count
    var note = report.addedCount > 0
        ? "Saved. The next dictation and meeting transcript use these words; earlier captures are unchanged (the user can fix past meetings from each rule in Transcripted › Settings › General)."
        : "Nothing new to save."
    if conflicts > 0 {
        note += " A conflict means the dictionary already turns that heard phrase into existing_fix; it was left as is. Tell the user, who can change it in Settings."
    }
    let reply = AddDictionaryWordsReply(
        added: report.addedCount,
        alreadyPresent: report.results.filter { $0.outcome == .alreadyPresent }.count,
        conflicts: conflicts,
        words: report.results.map {
            DictionaryWordReply(term: $0.term, heard: $0.heard, result: $0.outcome.rawValue, existingFix: $0.existingFix)
        },
        dictionaryRules: report.entryCount,
        maxRules: report.maxEntries,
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
