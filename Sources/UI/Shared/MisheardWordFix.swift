import Foundation

/// "Fix spelling…" on a word in a saved meeting transcript: saves the rule to
/// Corrections (the same locked write Settings › Corrections and the assistant
/// Add prompt use), then rewrites the open meeting, and optionally every other
/// saved meeting, through `DictionaryPastMeetingFix` (backed up, serialized,
/// only spoken text, only inside the meetings folder).
///
/// Nothing here logs or reports the words; they are the user's transcript text.
enum MisheardWordFix {
    enum Outcome: Equatable, Sendable {
        /// The rule is in Corrections. `changedMeetings` are the transcripts rewritten.
        case saved(changedMeetings: [URL])
        /// Corrections already maps this heard word to a different spelling.
        case differentSpellingExists
        /// The words can't be a Corrections rule (empty, unchanged, or not storable).
        case invalidWords
        /// Corrections is full or couldn't be written. Nothing was changed.
        case notSaved
    }

    static let maxHeardLength = 60

    /// The word to offer from what was selected in `line`: trimmed of spaces and
    /// edge punctuation, one short run of words, and actually part of the line.
    static func heardWord(fromSelection selection: String?, inLine line: String) -> String? {
        guard let selection else { return nil }
        let edge = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).union(.symbols)
        let word = selection.trimmingCharacters(in: edge)
        guard !word.isEmpty, word.count <= maxHeardLength,
              word.rangeOfCharacter(from: .newlines) == nil,
              word.rangeOfCharacter(from: .alphanumerics) != nil,
              line.range(of: word) != nil else { return nil }
        return word
    }

    static func save(
        heard: String,
        correct: String,
        fixingMeetingAt currentMeeting: URL,
        alsoPastMeetings: Bool,
        meetingsDirectory: URL,
        backups: DictionaryPastMeetingBackupStore,
        addRule: ([CustomDictionaryEntry]) -> CustomDictionaryApproval.Outcome = { CustomDictionaryApproval.add($0) },
        storedRules: () -> [CustomDictionaryEntry] = { CustomDictionaryPreferences.entries() }
    ) -> Outcome {
        let heard = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        let correct = CustomDictionaryFormat.normalizedTerm(correct.trimmingCharacters(in: .whitespacesAndNewlines))
        let rule = CustomDictionaryEntry(spoken: heard, replacement: correct)
        guard !heard.isEmpty, !correct.isEmpty, heard != correct,
              CustomDictionaryPreferences.entries(from: CustomDictionaryFormat.line(for: rule)) == [rule] else {
            return .invalidWords
        }

        switch addRule([rule]) {
        case .saved(_, let conflicts) where conflicts > 0:
            return .differentSpellingExists
        case .saved:
            break
        case .full, .failed, .gone:
            return .notSaved
        }

        let rules = storedRules()
        let saved = rules.first {
            $0.replacement == rule.replacement && CustomDictionaryFormat.isEquivalentHeard($0.spoken, rule.spoken)
        } ?? rule

        // Only files directly in the meetings folder are ever rewritten.
        let inLibrary = DictionaryPastMeetingFix.meetingTranscriptURLs(in: meetingsDirectory)
        var targets: [URL] = []
        let currentPath = currentMeeting.resolvingSymlinksInPath().standardizedFileURL.path
        if let current = inLibrary.first(where: { $0.resolvingSymlinksInPath().standardizedFileURL.path == currentPath }) {
            targets.append(current)
        }
        if alsoPastMeetings {
            let scan = DictionaryPastMeetingFix.scan(entries: rules, in: meetingsDirectory)[saved]
            for url in scan?.meetingURLs ?? [] where !targets.contains(url) { targets.append(url) }
        }
        guard !targets.isEmpty else { return .saved(changedMeetings: []) }

        let receipt = DictionaryPastMeetingFix.fix(saved, allEntries: rules, meetingsAt: targets, backups: backups)
        return .saved(changedMeetings: receipt.changes.map { URL(fileURLWithPath: $0.path) })
    }
}
