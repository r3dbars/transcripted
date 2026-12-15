import Foundation

/// "Fix spelling…" on a word, or a few words, in a saved meeting transcript.
/// With "Add to Corrections" ticked it saves the rule (the same locked write
/// Settings › Corrections and the assistant Add prompt use), rewrites the open
/// meeting, then offers the other meetings that still say it. Unticked, only
/// the selected spot changes and Corrections is left alone. Every write goes
/// through `DictionaryPastMeetingFix` (backed up, serialized, only spoken
/// text, only inside the meetings folder) and can be undone.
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
        heardSelection(inLine: line, selectedRange: range)?.word
    }

    /// The selection a fix acts on: a word or a few words on one line, and
    /// where they sit in it after trimming.
    struct Selection: Equatable, Sendable {
        let word: String
        /// UTF-16 range of `word` in the line, edge punctuation trimmed.
        let range: NSRange
    }

    /// `heardWord`, plus where the trimmed words sit in `line`, so a fix can
    /// change just that spot.
    static func heardSelection(inLine line: String, selectedRange range: NSRange) -> Selection? {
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
        return Selection(word: word, range: NSRange(location: start, length: end - start))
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

    /// A fix for one spot only, with "Add to Corrections" unticked. Nothing
    /// is saved as a rule, so common words and capitals-only changes are
    /// fine here; it only has to be a different, short, one-line spelling.
    static func spotFix(heard rawHeard: String, correct rawCorrect: String) -> Result<CustomDictionaryEntry, Refusal> {
        let heard = CustomDictionaryFormat.normalizedTerm(rawHeard)
        let correct = CustomDictionaryFormat.normalizedTerm(rawCorrect)
        guard !heard.isEmpty, !correct.isEmpty, heard != correct else { return .failure(.unchanged) }
        guard correct.count <= maxHeardLength else { return .failure(.notStorable) }
        return .success(CustomDictionaryEntry(spoken: heard, replacement: correct))
    }

    // MARK: - Suggestions

    /// Spellings to offer under "Correct to…": the person's Corrections (the
    /// right side of a rule, or a bare term) and saved people's names that
    /// look like what was heard or start with what's typed. Closest first,
    /// at most `limit`. Pure and cheap: a few hundred short strings.
    static func suggestions(
        heard: String,
        typed: String = "",
        corrections: [CustomDictionaryEntry],
        names: [String] = [],
        limit: Int = 3
    ) -> [String] {
        let heardText = CustomDictionaryFormat.normalizedTerm(heard)
        let typedText = CustomDictionaryFormat.normalizedTerm(typed)
        let heardKey = suggestionKey(heardText)
        let typedKey = suggestionKey(typedText)
        guard heardKey.count >= 2 else { return [] }

        var candidates: [(text: String, keys: [String])] = corrections.map {
            ($0.replacement, [suggestionKey($0.replacement), suggestionKey($0.spoken)])
        }
        candidates += names.map { ($0, [suggestionKey($0)]) }

        var best: [String: Double] = [:]
        for (rawText, keys) in candidates {
            let text = CustomDictionaryFormat.normalizedTerm(rawText)
            guard !text.isEmpty, text != heardText, text != typedText,
                  text.count <= maxHeardLength else { continue }
            var score = keys.map { similarity(heardKey, $0) }.max() ?? 0
            if !typedKey.isEmpty, keys.first?.hasPrefix(typedKey) == true {
                score = max(score, 0.6) + 0.5
            }
            guard score >= 0.5 else { continue }
            best[text] = max(best[text] ?? 0, score)
        }
        return best
            .sorted { lhs, rhs in
                lhs.value != rhs.value
                    ? lhs.value > rhs.value
                    : lhs.key.localizedCaseInsensitiveCompare(rhs.key) == .orderedAscending
            }
            .prefix(max(0, limit))
            .map(\.key)
    }

    /// Letters and digits only, lowercased, accents folded: "Post-Hog" and
    /// "post hog" compare as the same word.
    private static func suggestionKey(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .filter { $0.isLetter || $0.isNumber }
    }

    /// 1 for the same key, down to 0, by edit distance over the longer length.
    private static func similarity(_ lhs: String, _ rhs: String) -> Double {
        guard !lhs.isEmpty, !rhs.isEmpty else { return 0 }
        let a = Array(lhs), b = Array(rhs)
        var previous = Array(0...b.count)
        for i in 1...a.count {
            var current = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            previous = current
        }
        return 1 - Double(previous[b.count]) / Double(max(a.count, b.count))
    }

    // MARK: - Preview and save (call off the main actor: they read and write files)

    /// The saved meetings (this one included) the fix would change, for the
    /// confirm step before "past meetings too". Nil when none would.
    static func preview(
        _ plan: Plan,
        meetingsDirectory: URL,
        excluding openMeeting: URL? = nil,
        storedRules: () -> [CustomDictionaryEntry] = { CustomDictionaryPreferences.entries() },
        isCancelled: () -> Bool = { Task.isCancelled }
    ) -> DictionaryPastMeetingScan? {
        let rules = storedRules()
        guard let scan = DictionaryPastMeetingFix.scan(
            entry: plan.rewrite, allEntries: rules, in: meetingsDirectory, isCancelled: isCancelled
        ) else { return nil }
        // The open meeting was just fixed (or was busy); it isn't a past one.
        guard let openMeeting else { return scan }
        let openPath = canonicalPath(openMeeting)
        guard let open = scan.meetingURLs.first(where: { canonicalPath($0) == openPath }) else { return scan }
        let others = scan.meetingURLs.filter { $0 != open }
        guard !others.isEmpty else { return nil }
        let openSpots = (try? String(contentsOf: open, encoding: .utf8))
            .map { DictionaryPastMeetingFix.fixCount(of: plan.rewrite, allEntries: rules, in: $0) } ?? 0
        return DictionaryPastMeetingScan(meetingURLs: others, spotCount: max(others.count, scan.spotCount - openSpots))
    }

    /// Saves the rule to Corrections, then fixes every spot in the open
    /// meeting. Other meetings are offered afterwards (`preview`, then
    /// `DictionaryPastMeetingFix.fix`), the same as the Corrections editor.
    static func save(
        _ plan: Plan,
        fixingMeetingAt currentMeeting: URL,
        meetingsDirectory: URL,
        backups: DictionaryPastMeetingBackupStore,
        expectedCaptureID: String?? = nil,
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

        // Only files directly in the meetings folder are ever rewritten.
        let currentPath = canonicalPath(currentMeeting)
        guard let current = DictionaryPastMeetingFix.meetingTranscriptURLs(in: meetingsDirectory)
            .first(where: { canonicalPath($0) == currentPath }) else {
            return .saved(receipt: nil, openMeetingUpdated: false)
        }
        // When known, the file must still be the capture that was shown.
        let receipt = DictionaryPastMeetingFix.fix(
            plan.rewrite, allEntries: storedRules(), meetingsAt: [current], backups: backups
        ) { _, raw in
            guard let expected = expectedCaptureID else { return true }
            return DictionaryPastMeetingFix.captureID(inMarkdown: raw[...]) == expected
        }
        let openMeetingUpdated = receipt.changes.contains { $0.path == current.path }
        return .saved(receipt: receipt.changes.isEmpty ? nil : receipt, openMeetingUpdated: openMeetingUpdated)
    }

    enum SpotOutcome: Equatable, Sendable {
        /// The one spot changed; the receipt is for Undo.
        case fixed(DictionaryPastMeetingFixReceipt)
        /// The meeting changed since it was shown, or the words sit in a link
        /// or code. Nothing was written.
        case notFound
        /// Being re-transcribed, or couldn't be read, backed up or written.
        case busy
    }

    /// Changes only the selected spot in `meeting` (backed up, Undo through
    /// `DictionaryPastMeetingFix.undo`). Corrections is never touched. The
    /// meeting has to be directly in the meetings folder.
    static func fixSpot(
        _ fix: CustomDictionaryEntry,
        at spot: MisheardWordSpot,
        inMeetingAt meeting: URL,
        meetingsDirectory: URL,
        backups: DictionaryPastMeetingBackupStore,
        expectedCaptureID: String?? = nil
    ) -> SpotOutcome {
        let path = canonicalPath(meeting)
        guard let url = DictionaryPastMeetingFix.meetingTranscriptURLs(in: meetingsDirectory)
            .first(where: { canonicalPath($0) == path }) else { return .notFound }
        // When known, the file must still be the capture that was shown.
        return DictionaryPastMeetingFix.fixOneSpot(fix, at: spot, inMeetingAt: url, backups: backups) { raw in
            guard let expected = expectedCaptureID else { return true }
            return DictionaryPastMeetingFix.captureID(inMarkdown: raw[...]) == expected
        }
    }

    /// Undoes the popover's fixes, newest first, as one result. Meetings that
    /// were busy keep their backups and come back in `remaining`.
    static func undo(
        _ receipts: [DictionaryPastMeetingFixReceipt],
        meetingsDirectory: URL,
        backups: DictionaryPastMeetingBackupStore
    ) -> (result: DictionaryPastMeetingUndoResult, remaining: [DictionaryPastMeetingFixReceipt]) {
        let results = receipts.map { DictionaryPastMeetingFix.undo($0, meetingsDirectory: meetingsDirectory, backups: backups) }
        let combined = DictionaryPastMeetingUndoResult(
            restoredURLs: results.flatMap(\.restoredURLs),
            keptCount: results.reduce(0) { $0 + $1.keptCount },
            missingBackupCount: results.reduce(0) { $0 + $1.missingBackupCount },
            busyCount: results.reduce(0) { $0 + $1.busyCount }
        )
        return (combined, results.compactMap(\.remaining))
    }

    /// Each meeting's `capture_id` (nil without one), so a confirmed fix
    /// only writes the captures that were counted, not whatever took a
    /// counted file's name since.
    static func captureIDs(of urls: [URL]) -> [String: String?] {
        var ids: [String: String?] = [:]
        for url in urls {
            ids[url.path] = captureID(of: url)
        }
        return ids
    }

    /// For `DictionaryPastMeetingFix.fix`: true only for a counted meeting
    /// that is still the same capture, checked on the text being rewritten.
    static func isCountedCapture(_ url: URL, raw: String, counted: [String: String?]) -> Bool {
        guard let id = counted[url.path] else { return false }
        return DictionaryPastMeetingFix.captureID(inMarkdown: raw[...]) == id
    }

    static func captureID(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let head = String(decoding: (try? handle.read(upToCount: 4096)) ?? Data(), as: UTF8.self)
        return DictionaryPastMeetingFix.captureID(inMarkdown: head[...])
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }
}

/// One spot in a saved meeting's transcript the person pointed at: the row
/// (its index in the parsed transcript lines and its text, so a meeting that
/// changed since it was shown is refused) and the UTF-16 range in that text.
struct MisheardWordSpot: Equatable, Sendable {
    let lineIndex: Int
    /// The row's clock string, checked with its text.
    let lineTime: String
    let lineText: String
    let range: NSRange
}

/// The popover's words, kept here so tests can pin them.
enum MisheardWordFixCopy {
    static func everyOccurrence(_ heard: String) -> String {
        "Every \u{201C}\(heard)\u{201D} in this meeting changes, in any capitalization."
    }

    static let onlyThisSpot = "Only this spot changes. Corrections stays as it is."
    static let addToCorrections = "Add to Corrections"

    static func rule(heard: String, correct: String) -> String {
        let right = CustomDictionaryFormat.normalizedTerm(correct)
        return "\(heard) \u{2192} \(right.isEmpty ? "\u{2026}" : right)"
    }

    static func saveAction(addToCorrections: Bool) -> String {
        addToCorrections ? "Save to Corrections" : "Fix this spot"
    }

    static let fixedSpot = "Fixed this spot."
    static let spotNotFound = "Couldn\u{2019}t find that spot anymore. The meeting may have changed, or the words are in a link or code."
    static let spotBusy = "This meeting is busy right now. Try again in a moment."
    static let untickHint = " Untick Add to Corrections to fix just this spot."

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

    static func undone(_ result: DictionaryPastMeetingUndoResult, ruleSaved: Bool = true) -> String {
        var parts: [String] = []
        if !result.restoredURLs.isEmpty {
            if !ruleSaved {
                parts.append("Put that spot back.")
            } else {
                parts.append(result.restoredURLs.count == 1
                    ? "Put 1 meeting back. The rule stays in Corrections."
                    : "Put \(result.restoredURLs.count) meetings back. The rule stays in Corrections.")
            }
        }
        if let note = DictionaryPastMeetingFixCopy.undone(result) { parts.append(note) }
        return parts.isEmpty ? "Nothing to undo." : parts.joined(separator: " ")
    }
}
