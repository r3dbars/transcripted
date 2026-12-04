// DictionaryRequestPromptPolicy.swift
// Copy and layout rules for the prompt that asks the user to approve words
// an AI assistant wants in their custom dictionary (staged by the MCP helper's
// add_dictionary_words). Foundation-pure; the panel only draws this.

import Foundation

struct DictionaryRequestPromptContent: Equatable {
    let title: String
    let subtitle: String
    /// One line per rule, "post hog → PostHog" or the bare term.
    let lines: [String]
    /// "+3 more", when not every rule fits.
    let moreLine: String?
    /// After a failed Add: why, in words. The request stays.
    let problem: String?
    let addTitle = "Add"
    let ignoreTitle = "Ignore"

    static let maxShownLines = 8

    init(request: CustomDictionaryRequest, problem: String? = nil) {
        let count = request.rules.count
        title = count == 1
            ? "Add 1 word from your AI assistant?"
            : "Add \(count) words from your AI assistant?"
        subtitle = "For your dictionary, so dictation and meetings spell them right. Only Add saves them."
        let all = request.rules.map { rule in
            rule.heard == rule.term ? rule.term : "\(rule.heard) → \(rule.term)"
        }
        lines = Array(all.prefix(Self.maxShownLines))
        moreLine = all.count > Self.maxShownLines ? "+\(all.count - Self.maxShownLines) more" : nil
        self.problem = problem
    }

    var accessibilityValue: String {
        ([title] + lines + [moreLine, problem].compactMap { $0 }).joined(separator: ". ")
    }
}

enum DictionaryRequestPromptPolicy {
    /// Wait this long after launch before the first look, so no panel is made
    /// while the app is still starting (an NSPanel at launch can hang on the
    /// Sidecar device cache; see AppLaunchWindowPolicy).
    static let firstScanDelaySeconds: TimeInterval = 8
    /// Safety net if a folder event is missed.
    static let rescanIntervalSeconds: TimeInterval = 300

    /// What the prompt does after Add.
    enum AfterAdd: Equatable {
        /// Remove the request and show the next one.
        case done
        /// Keep the request and show why on the prompt.
        case keep(problem: String)
    }

    static func afterAdd(_ outcome: CustomDictionaryApproval.Outcome) -> AfterAdd {
        switch outcome {
        case .added, .nothingNew:
            return .done
        case .full(let message), .failed(let message):
            return .keep(problem: message)
        }
    }
}
