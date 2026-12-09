import Foundation

/// "Fix spelling…" on a word in a saved meeting transcript: saves the rule to
/// Corrections (the same locked write Settings › Corrections and the assistant
/// Add prompt use), then rewrites the open meeting, and optionally every other
/// saved meeting, through `DictionaryPastMeetingFix` (backed up, serialized,
/// only spoken text, only inside the meetings folder).
///
/// Nothing here logs or reports the words; they are the user's transcript text.
enum MisheardWordFix {
    /// A checked fix. `rule` is what Corrections stores; `rewrite` is what
    /// changes the saved transcripts. They differ for a capitals-only fix:
    /// Corrections keeps the bare term ("PostHog"), and the rewrite still
    /// turns "posthog" into "PostHog".
    struct Plan: Equatable, Sendable {
        let rule: CustomDictionaryEntry
        let rewrite: CustomDictionaryEntry
    }

    /// Why a fix isn't saved. Nothing was written.
    enum Refusal: Error, Equatable, Sendable {
        /// Empty, or the same as what was heard.
        case unchanged
        /// Only lowercases the word: it would flatten capitals everywhere.
        case lowercaseOnly
        /// The heard words are so common the rule would rewrite ordinary speech.
        case commonWords
        /// Can't be stored as a Corrections line (too long, a "->" in it, …).
        case notStorable
    }

    enum Outcome: Equatable, Sendable {
        /// The rule is in Corrections. `receipt` lists the meetings rewritten
        /// (nil when none were), for Undo. `openMeetingUpdated` is false when
        /// the meeting on screen wasn't changed (busy, moved, or the word sits
        /// in a link or code).
        case saved(receipt: DictionaryPastMeetingFixReceipt?, openMeetingUpdated: Bool)
        /// Corrections already maps this heard word to a different spelling.
        case differentSpellingExists
        /// Corrections has no room; the message says what to do.
        case full(String)
        /// Corrections couldn't be written. Nothing was changed.
        case notSaved
    }

    static let maxHeardLength = CustomDictionaryValidation.maxTermLength

    // MARK: - The selected word

    /// Trimmed from the start of a selection: spaces, quotes, brackets and
    /// sentence punctuation. Symbols stay, so "C++" and "C#" survive.
    private static let leadingEdge = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "\"'\u{2018}\u{2019}\u{201C}\u{201D}\u{00AB}\u{00BB}([{<,;:!?\u{2026}"))
    /// The same at the end, plus the full stop and closing brackets.
    private static let trailingEdge = leadingEdge.union(CharacterSet(charactersIn: ".)]}>"))

    /// The word to offer from the selection `range` (UTF-16, as an AppKit text
    /// view reports it) in `line`. Edge punctuation is trimmed; the rest must
    /// sit on word boundaries (a drag that stops inside a word offers
    /// nothing, since no rule would match it), stay on one line, be short,
    /// and hold a letter or digit.
    static func heardWord(inLine line: String, selectedRange range: NSRange) -> String? {
        let text = line as NSString
        guard range.location != NSNotFound, range.length > 0, NSMaxRange(range) <= text.length else { return nil }

        var start = range.location
        var end = NSMaxRange(range)
        while start < end, let scalar = UnicodeScalar(text.character(at: start)) {
            let isLoneFullStop = scalar == "." && (start + 1 == end || isWhitespace(text, at: start + 1))
            guard leadingEdge.contains(scalar) || isLoneFullStop else { break }
            start += 1
        }
        while end > start, let scalar = UnicodeScalar(text.character(at: end - 1)), trailingEdge.contains(scalar) {
            end -= 1
        }
        guard start < end else { return nil }

        let selected = text.substring(with: NSRange(location: start, length: end - start))
        guard selected.rangeOfCharacter(from: .newlines) == nil else { return nil }
        if isWordCharacter(text, at: start), start > 0, isWordCharacter(text, at: start - 1) { return nil }
        if isWordCharacter(text, at: end - 1), end < text.length, isWordCharacter(text, at: end) { return nil }

        let word = CustomDictionaryFormat.normalizedTerm(selected)
        guard !word.isEmpty, word.count <= maxHeardLength,
              word.rangeOfCharacter(from: .alphanumerics) != nil else { return nil }
        return word
    }

    private static func isWhitespace(_ text: NSString, at index: Int) -> Bool {
        guard let scalar = UnicodeScalar(text.character(at: index)) else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    /// Letters, digits and "_", the same set the Corrections matcher treats as
    /// part of a word.
    private static func isWordCharacter(_ text: NSString, at index: Int) -> Bool {
        let range = text.rangeOfComposedCharacterSequence(at: index)
        guard let character = text.substring(with: range).first else { return false }
        return character.isLetter || character.isNumber || character == "_"
    }

    // MARK: - Checking the fix

    static func plan(heard rawHeard: String, correct rawCorrect: String) -> Result<Plan, Refusal> {
        let heard = CustomDictionaryFormat.normalizedTerm(rawHeard)
        let correct = CustomDictionaryFormat.normalizedTerm(rawCorrect)
        guard !heard.isEmpty, !correct.isEmpty, heard != correct else { return .failure(.unchanged) }
        if heard.caseInsensitiveCompare(correct) == .orderedSame, correct == correct.lowercased() {
            return .failure(.lowercaseOnly)
        }
        if CustomDictionaryValidation.isOnlyCommonWords(heard) { return .failure(.commonWords) }
        // The same checks the assistant's and the CLI's words get. A capitals-only
        // fix comes back as the bare term, the way Corrections stores those.
        guard let rule = try? CustomDictionaryValidation.validated([(term: correct, heard: heard)]).first else {
            return .failure(.notStorable)
        }
        return .success(Plan(rule: rule, rewrite: CustomDictionaryEntry(spoken: heard, replacement: correct)))
    }

    // MARK: - Preview and save (call off the main actor: they read and write files)

    /// The saved meetings (this one included) the fix would change, for the
    /// confirm step before "past meetings too". Nil when none would.
    static func preview(
        _ plan: Plan,
        meetingsDirectory: URL,
        storedRules: () -> [CustomDictionaryEntry] = { CustomDictionaryPreferences.entries() },
        isCancelled: () -> Bool = { Task.isCancelled }
    ) -> DictionaryPastMeetingScan? {
        DictionaryPastMeetingFix.scan(
            entry: plan.rewrite, allEntries: storedRules(), in: meetingsDirectory, isCancelled: isCancelled
        )
    }

    static func save(
        _ plan: Plan,
        fixingMeetingAt currentMeeting: URL,
        alsoPastMeetings: Bool,
        meetingsDirectory: URL,
        backups: DictionaryPastMeetingBackupStore,
        addRule: ([CustomDictionaryEntry]) -> CustomDictionaryApproval.Outcome = { CustomDictionaryApproval.add($0) },
        storedRules: () -> [CustomDictionaryEntry] = { CustomDictionaryPreferences.entries() }
    ) -> Outcome {
        switch addRule([plan.rule]) {
        case .saved(_, let conflicts) where conflicts > 0:
            return .differentSpellingExists
        case .saved:
            break
        case .full(let problem):
            return .full(problem)
        case .failed, .gone:
            return .notSaved
        }

        let rules = storedRules()
        // Only files directly in the meetings folder are ever rewritten.
        let inLibrary = DictionaryPastMeetingFix.meetingTranscriptURLs(in: meetingsDirectory)
        let currentPath = canonicalPath(currentMeeting)
        let current = inLibrary.first { canonicalPath($0) == currentPath }
        var targets: [URL] = current.map { [$0] } ?? []
        if alsoPastMeetings,
           let scan = DictionaryPastMeetingFix.scan(entry: plan.rewrite, allEntries: rules, in: meetingsDirectory) {
            for url in scan.meetingURLs where !targets.contains(url) { targets.append(url) }
        }
        guard !targets.isEmpty else { return .saved(receipt: nil, openMeetingUpdated: false) }

        let receipt = DictionaryPastMeetingFix.fix(plan.rewrite, allEntries: rules, meetingsAt: targets, backups: backups)
        let openMeetingUpdated = current.map { url in receipt.changes.contains { $0.path == url.path } } ?? false
        return .saved(receipt: receipt.changes.isEmpty ? nil : receipt, openMeetingUpdated: openMeetingUpdated)
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }
}

/// The popover's words, kept here so tests can pin them.
enum MisheardWordFixCopy {
    static func everyOccurrence(_ heard: String) -> String {
        "Every \u{201C}\(heard)\u{201D} in this meeting changes, in any capitalization."
    }

    static func refusal(_ refusal: MisheardWordFix.Refusal, heard: String) -> String? {
        switch refusal {
        case .unchanged:
            return nil
        case .lowercaseOnly:
            return "Corrections won\u{2019}t save a rule that only lowercases a word. It would lowercase it everywhere, even where the capital is right."
        case .commonWords:
            return "\u{201C}\(heard)\u{201D} is too common to change everywhere. Pick the distinctive word."
        case .notStorable:
            return "That spelling can\u{2019}t be saved as a correction."
        }
    }

    static func confirm(_ plan: MisheardWordFix.Plan, scan: DictionaryPastMeetingScan) -> String {
        let spots = scan.spotCount == 1 ? "1 spot" : "\(scan.spotCount) spots"
        let meetings = scan.meetingCount == 1 ? "1 meeting" : "\(scan.meetingCount) meetings"
        return "\u{201C}\(plan.rewrite.spoken)\u{201D} becomes \u{201C}\(plan.rewrite.replacement)\u{201D} in \(spots) across \(meetings). You can undo this."
    }

    static func saved(receipt: DictionaryPastMeetingFixReceipt?, openMeetingUpdated: Bool) -> String {
        var parts: [String] = []
        if let receipt {
            parts.append("Saved to Corrections. " + DictionaryPastMeetingFixCopy.fixed(count: receipt.fixedCount, remaining: receipt.skippedCount))
        } else {
            parts.append("Saved to Corrections.")
        }
        if !openMeetingUpdated {
            parts.append("This meeting couldn\u{2019}t be updated. It may be busy, or the word is in a link or code.")
        }
        return parts.joined(separator: " ")
    }

    static let counting = "Counting meetings\u{2026}"
    static let differentSpelling = "Corrections already has a different spelling for this word."
    static let notSaved = "Couldn\u{2019}t save to Corrections. Try again."

    static func undone(_ result: DictionaryPastMeetingUndoResult) -> String {
        var parts: [String] = []
        if !result.restoredURLs.isEmpty {
            parts.append(result.restoredURLs.count == 1
                ? "Put 1 meeting back. The rule stays in Corrections."
                : "Put \(result.restoredURLs.count) meetings back. The rule stays in Corrections.")
        }
        if let note = DictionaryPastMeetingFixCopy.undone(result) { parts.append(note) }
        return parts.isEmpty ? "Nothing to undo." : parts.joined(separator: " ")
    }
}
