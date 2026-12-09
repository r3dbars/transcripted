import Foundation

/// One word the reader clicked in an open meeting's transcript: which shown
/// line, the line's text as shown, and where the word sits in it (UTF-16).
struct MeetingWordFixSpot: Equatable, Sendable {
    let lineIndex: Int
    let lineText: String
    let wordRange: NSRange

    var word: String { (lineText as NSString).substring(with: wordRange) }
}

/// Fixes one misheard word in one saved meeting, from the transcript on the
/// Meetings page. Only that spot changes; the Corrections list and the other
/// meetings are the caller's choice (`CustomDictionaryApproval.add` and
/// `DictionaryPastMeetingsModel`).
///
/// The spot is found again in the file, never trusted from the screen: the
/// file is re-read and re-parsed the way the card parses it, the clicked line
/// must still read the same, and the file's spoken text must read like the
/// screen up to the clicked word. The word's place is then counted among the
/// same whole-word matches on both sides. If anything disagrees, nothing is
/// written. Writes go through the
/// same backup and receipt as the Corrections past-meetings fix, so Undo
/// works the same way (and survives a relaunch).
enum MeetingTranscriptWordFix {
    enum Failure: Error, Equatable {
        /// The line on screen no longer matches the file (it was re-transcribed,
        /// fixed elsewhere, or renamed).
        case lineChanged
        /// The word couldn't be matched to one spot in the file's spoken text.
        case spotNotFound
        /// Empty, multi-line, or the same as the word.
        case invalidReplacement
        /// The file is busy (being re-transcribed or renamed) or couldn't be
        /// read, backed up or written.
        case couldNotWrite

        var message: String {
            switch self {
            case .lineChanged:
                return "This line changed since it was shown. Close this and try again."
            case .spotNotFound:
                return "Couldn\u{2019}t find that word in the saved meeting, so nothing changed."
            case .invalidReplacement:
                return "Type the right spelling first."
            case .couldNotWrite:
                return "Couldn\u{2019}t change this meeting just now. It may be busy; try again in a moment."
            }
        }
    }

    private static let wordPattern = try? NSRegularExpression(
        pattern: #"[\p{L}\p{N}_]+(?:['’\-][\p{L}\p{N}_]+)*"#
    )

    /// The clickable words in a shown line, in order. A word keeps its inner
    /// apostrophes and hyphens ("don't", "e-mail"); edge punctuation isn't
    /// part of it.
    static func wordRanges(in lineText: String) -> [NSRange] {
        guard let wordPattern else { return [] }
        let ns = lineText as NSString
        return wordPattern.matches(in: lineText, range: NSRange(location: 0, length: ns.length)).map(\.range)
    }

    /// The replacement as it will be written: trimmed, one line, and not the
    /// same text as the word.
    static func cleanedReplacement(_ raw: String, for word: String) -> String? {
        let cleaned = CustomDictionaryFormat.normalizedTerm(raw)
        guard !cleaned.isEmpty, cleaned != word else { return nil }
        return cleaned
    }

    // MARK: - Pure text

    /// `markdown` with only the clicked word replaced, or why not.
    static func replacing(
        _ spot: MeetingWordFixSpot,
        with rawReplacement: String,
        in markdown: String
    ) -> Result<String, Failure> {
        let word = spot.word
        guard let replacement = cleanedReplacement(rawReplacement, for: word) else {
            return .failure(.invalidReplacement)
        }
        let lines = HomeMeetingPreviewContent.make(from: markdown).transcriptLines
        guard spot.lineIndex >= 0, spot.lineIndex < lines.count,
              lines[spot.lineIndex].text == spot.lineText else {
            return .failure(.lineChanged)
        }
        guard let matcher = CustomDictionaryTextProcessor.matcher(for: word) else {
            return .failure(.spotNotFound)
        }

        func matches(in text: String) -> [NSRange] {
            matcher.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).map(\.range)
        }

        guard matches(in: spot.lineText).contains(spot.wordRange) else { return .failure(.spotNotFound) }

        // Everything shown up to and including the clicked word must read the
        // same as the file's spoken text (spacing aside). Then the clicked
        // word is the same numbered match on both sides. Text the card shows
        // after it (notes glued onto the last line) doesn't matter.
        let clickedLinePrefix = (spot.lineText as NSString).substring(to: NSMaxRange(spot.wordRange))
        let shownPrefix = collapsedSpaces(
            (lines[..<spot.lineIndex].map(\.text) + [clickedLinePrefix]).joined(separator: " ")
        )
        let spokenText = collapsedSpaces(DictionaryPastMeetingFix.spokenSegments(in: markdown).joined(separator: " "))
        guard spokenText.hasPrefix(shownPrefix) else { return .failure(.spotNotFound) }
        let target = matches(in: shownPrefix).count - 1
        guard target >= 0 else { return .failure(.spotNotFound) }

        var seen = 0
        var replaced = false
        let rewritten = DictionaryPastMeetingFix.forEachSpokenSegment(in: markdown) { segment in
            guard !replaced else { return nil }
            let ranges = matches(in: segment)
            defer { seen += ranges.count }
            guard target < seen + ranges.count else { return nil }
            replaced = true
            let mutable = NSMutableString(string: segment)
            mutable.replaceCharacters(in: ranges[target - seen], with: replacement)
            return mutable as String
        }
        guard replaced, rewritten != markdown else { return .failure(.spotNotFound) }
        return .success(rewritten)
    }

    private static func collapsedSpaces(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // MARK: - File

    /// Rewrites the one spot in the meeting at `url`, backing the original up
    /// first. The receipt is the same kind a Corrections past-meetings fix
    /// saves, so `DictionaryPastMeetingFix.undo` puts it back.
    static func apply(
        _ spot: MeetingWordFixSpot,
        replacement: String,
        meetingAt url: URL,
        backups: DictionaryPastMeetingBackupStore,
        now: Date = Date(),
        fileManager: FileManager = .default
    ) -> Result<DictionaryPastMeetingFixReceipt, Failure> {
        guard let cleaned = cleanedReplacement(replacement, for: spot.word) else {
            return .failure(.invalidReplacement)
        }
        let id = UUID().uuidString
        do {
            let outcome: Result<DictionaryPastMeetingFileChange, Failure> =
                try MeetingTranscriptFileUpdateSerializer.sync(protecting: [url]) {
                    () throws -> Result<DictionaryPastMeetingFileChange, Failure> in
                    let raw = try String(contentsOf: url, encoding: .utf8)
                    switch replacing(spot, with: cleaned, in: raw) {
                    case .failure(let failure):
                        return .failure(failure)
                    case .success(let updated):
                        let backupFilename = try backups.writeBackup(raw, id: id, index: 0, fileManager: fileManager)
                        try DictionaryPastMeetingFix.writePreservingCreationDate(updated, to: url, fileManager: fileManager)
                        return .success(DictionaryPastMeetingFileChange(
                            path: url.path,
                            backupFilename: backupFilename,
                            updatedSHA256: DictionaryPastMeetingFix.sha256(updated)
                        ))
                    }
                }
            switch outcome {
            case .failure(let failure):
                backups.remove(id: id, fileManager: fileManager)
                return .failure(failure)
            case .success(let change):
                let receipt = DictionaryPastMeetingFixReceipt(
                    id: id,
                    createdAt: now,
                    spoken: spot.word,
                    replacement: cleaned,
                    changes: [change],
                    skippedCount: 0
                )
                // Undo still works this session if saving fails; only the
                // after-relaunch Undo is lost.
                try? backups.save(receipt, fileManager: fileManager)
                return .success(receipt)
            }
        } catch {
            backups.remove(id: id, fileManager: fileManager)
            return .failure(.couldNotWrite)
        }
    }
}

/// Copy for the word-fix popover. Kept out of the SwiftUI file so fast tests
/// can check it.
enum MeetingWordFixCopy {
    static func title(_ word: String) -> String {
        "Fix \u{201C}\(word)\u{201D}"
    }

    static let fieldPlaceholder = "Right spelling"
    static let addToCorrections = "Also add to Corrections"
    static let fixAction = "Fix"
    static let fixed = "Fixed in this meeting."
    static let undone = "Put back the way it was."

    static func addToCorrectionsHint(_ word: String, _ replacement: String?) -> String {
        guard let replacement, !replacement.isEmpty else { return "Future meetings get the same fix." }
        return "\u{201C}\(word)\u{201D} \u{2192} \u{201C}\(replacement)\u{201D} in future meetings too."
    }

    /// What the Corrections save did, or nil when there's nothing to say.
    static func correctionsNote(_ outcome: CustomDictionaryApproval.Outcome, entry: CustomDictionaryEntry) -> String? {
        switch outcome {
        case .saved(let added, let conflicts):
            if added > 0 { return "Added to Corrections." }
            if conflicts > 0 {
                return "\u{201C}\(entry.spoken)\u{201D} already has a different fix in Corrections, so that stays."
            }
            return "Already in Corrections."
        case .full(let message), .failed(let message):
            return message
        case .gone:
            return nil
        }
    }

    /// Undo of the meeting fix also takes back a rule this fix added.
    static func undoneCorrection(removed: Bool) -> String? {
        removed ? "Removed it from Corrections too." : nil
    }
}

extension MeetingTranscriptWordFix {
    /// The Corrections text without `entry`'s line, for Undo of a rule this
    /// fix added. Returns nil when the rule isn't there as added (the user
    /// edited or removed it since), so Undo never removes someone else's rule.
    static func removingAddedCorrection(_ entry: CustomDictionaryEntry, from raw: String) -> String? {
        var lines = raw.components(separatedBy: "\n")
        guard let index = lines.lastIndex(where: { CustomDictionaryFormat.entries(from: $0).first == entry }) else {
            return nil
        }
        lines.remove(at: index)
        return lines.joined(separator: "\n")
    }
}
