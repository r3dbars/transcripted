import ArgumentParser
import Foundation
import TranscriptedCaptureKit

/// `add-dictionary-words`: the CLI side of the MCP helper's
/// `add_dictionary_words`. Same store, same rules: it only appends words to
/// the app's custom dictionary, never edits or removes one, and repeating it
/// changes nothing. Prints only to this terminal; nothing is logged.
struct AddDictionaryWords: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add-dictionary-words",
        abstract: "Add words to the Transcripted custom dictionary (append only).",
        discussion: """
        Each word is either a spelling ("PostHog") or what transcription wrote and the fix \
        ("post hog -> PostHog"). Up to \(CustomDictionaryStore.maxAdditionsPerCall) words, each up to \
        \(CustomDictionaryStore.maxTermLength) characters. Words already in the dictionary are left as they are; \
        a heard phrase that already has a different fix is reported and not changed. The next dictation and \
        meeting transcript use the new words.
        """
    )

    @Argument(help: "Words to add: \"Term\" or \"heard -> Term\".")
    var words: [String] = []

    @Flag(name: .long, help: "Output JSON instead of text.")
    var json: Bool = false

    func run() throws {
        let additions = DictionaryCommandInput.additions(from: words)
        let storage: CustomDictionaryStorage
        switch AppDefaultsDictionaryStorage.resolve() {
        case .storage(let resolved):
            storage = resolved
        case .refused(let reason):
            throw ValidationError(reason)
        }

        let report: CustomDictionaryAddReport
        do {
            report = try CustomDictionaryStore.add(additions, to: storage)
        } catch let error as CustomDictionaryInputError {
            throw ValidationError(error.message)
        } catch let error as CustomDictionaryWriteError {
            FileHandle.standardError.write(Data((error.message + "\n").utf8))
            throw ExitCode.failure
        }
        print(json ? try DictionaryCommandOutput.json(report) : DictionaryCommandOutput.text(report))
    }
}

enum DictionaryCommandInput {
    /// "heard -> Term" splits at the first arrow; anything else is a term.
    static func additions(from arguments: [String]) -> [CustomDictionaryAddition] {
        arguments.map { argument in
            guard let arrow = argument.range(of: "->") else {
                return CustomDictionaryAddition(term: argument)
            }
            return CustomDictionaryAddition(
                term: String(argument[arrow.upperBound...]),
                heard: String(argument[..<arrow.lowerBound])
            )
        }
    }
}

enum DictionaryCommandOutput {
    static func text(_ report: CustomDictionaryAddReport) -> String {
        var lines = report.results.map { result -> String in
            let rule = result.heard.map { "\($0) -> \(result.term)" } ?? result.term
            switch result.outcome {
            case .added:
                return "added: \(rule)"
            case .alreadyPresent:
                return "already there: \(rule)"
            case .conflict:
                return "left alone: \(result.heard ?? result.term) already becomes \(result.existingFix ?? "something else")"
            }
        }
        lines.append("Dictionary: \(report.entryCount) of \(report.maxEntries) rules.")
        return lines.joined(separator: "\n")
    }

    struct Document: Codable {
        struct Word: Codable {
            let term: String
            let heard: String?
            let result: String
            let existingFix: String?

            enum CodingKeys: String, CodingKey {
                case term, heard, result
                case existingFix = "existing_fix"
            }
        }

        let added: Int
        let words: [Word]
        let dictionaryRules: Int
        let maxRules: Int

        enum CodingKeys: String, CodingKey {
            case added, words
            case dictionaryRules = "dictionary_rules"
            case maxRules = "max_rules"
        }
    }

    static func json(_ report: CustomDictionaryAddReport) throws -> String {
        let document = Document(
            added: report.addedCount,
            words: report.results.map {
                Document.Word(term: $0.term, heard: $0.heard, result: $0.outcome.rawValue, existingFix: $0.existingFix)
            },
            dictionaryRules: report.entryCount,
            maxRules: report.maxEntries
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(data: try encoder.encode(document), encoding: .utf8) ?? "{}"
    }
}
