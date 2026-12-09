// DictionaryRequestPromptPolicy.swift
// Copy and layout rules for the prompt that asks the user to approve words
// an AI assistant wants in their custom dictionary (staged by the MCP helper's
// add_dictionary_words). Foundation-pure; the panel only draws this.

import Foundation

struct DictionaryRequestPromptContent: Equatable {
    let title: String
    let subtitle: String
    /// Every rule Add would save, one per line ("post hog → PostHog" or the
    /// bare term). Never truncated or summarized: the user approves exactly
    /// what they can read.
    let lines: [String]
    /// After a failed Add: why, in words. The request stays.
    let problem: String?
    /// The answer card after Add left some words out: only a Done button.
    let isResult: Bool
    let addTitle = "Add"
    let ignoreTitle = "Ignore"
    let doneTitle = "Done"

    init(request: CustomDictionaryRequest, problem: String? = nil) {
        let count = request.rules.count
        title = count == 1
            ? "Add 1 word from your AI assistant?"
            : "Add \(count) words from your AI assistant?"
        subtitle = "For your dictionary, so dictation and meetings spell them right. Only Add saves them."
        lines = request.rules.map { rule in
            rule.heard == rule.term ? rule.term : "\(rule.heard) → \(rule.term)"
        }
        self.problem = problem
        isResult = false
    }

    /// What Add did when not every word went in.
    init(result title: String, detail: String) {
        self.title = title
        subtitle = detail
        lines = []
        problem = nil
        isResult = true
    }

    var accessibilityValue: String {
        ([title, subtitle] + lines + [problem].compactMap { $0 }).joined(separator: ". ")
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
        /// Remove the request and close (or show the next one).
        case done
        /// Remove the request and say what was left out, with Done.
        case doneWithResult(title: String, detail: String)
        /// Keep the request and show why on the prompt.
        case keep(problem: String)
    }

    static func afterAdd(_ outcome: CustomDictionaryApproval.Outcome) -> AfterAdd {
        switch outcome {
        case .saved(let added, let conflicts) where conflicts > 0:
            let skipped = conflicts == 1
                ? "1 word wasn't added: your dictionary already has a different fix for it."
                : "\(conflicts) words weren't added: your dictionary already has a different fix for them."
            let title: String
            switch added {
            case 0: title = "No words added"
            case 1: title = "Added 1 word"
            default: title = "Added \(added) words"
            }
            let change = conflicts == 1 ? "Change it" : "Change them"
            return .doneWithResult(
                title: title,
                detail: "\(skipped) \(change) in Settings › General if you want."
            )
        case .saved, .gone:
            return .done
        case .full(let message), .failed(let message):
            return .keep(problem: message)
        }
    }
}
