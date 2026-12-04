import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

/// What "Don't keep" needs from the rest of the app before it may delete a
/// meeting's audio ahead of the 7-day fallback. The meeting session builds it
/// on the main actor (`MeetingSessionController.dontKeepAudioContext()`) and
/// returns nil whenever it can't answer safely: saved people still moving to a
/// new voice model, a speaker review waiting for answers, or any transcription
/// work (including a "Transcribe again" still copying its audio).
struct MeetingDontKeepAudioContext: Sendable {
    /// Of the saved-voice ids a transcript still lists as waiting
    /// (`source: db_pending`), the ones that still wait, or nil when the
    /// people database can't say. Called off the main actor and never while
    /// the transcript serializer is held.
    let waitingSavedVoices: @Sendable (Set<UUID>) -> Set<UUID>?
    /// Calls the person skipped on the Speakers page
    /// (`SpeakerReviewSkippedCalls` keys): their voices count as dismissed.
    let skippedCallKeys: Set<String>
    /// `SpeakerAnswersGeneration` when this context was built. A deletion is
    /// carried out only while it is still current.
    var answersGeneration: UInt64 = SpeakerAnswersGeneration.current
}

/// Whether "Don't keep" may delete one meeting's audio now. Two things must
/// be true:
///
/// 1. The transcript is the final one: a Transcripted meeting with the
///    expected capture id, a transcript section with words in it, and not the
///    partial system-only transcript written when the mic track was unusable.
/// 2. Its speakers are done: no row the transcript lists as waiting
///    (`db_pending`) still points at a saved voice. Every answer rewrites the
///    row: naming or merging a voice on the Speakers page or in the island
///    makes it a named row, marking it as You does too, and the island's Later
///    points a tentative match at a new unnamed voice. So a waiting row whose
///    voice still exists, named or not, is a question nobody answered yet (a
///    tentative "Is this Dana?" included). A voice merged into a named person
///    no longer waits, and a call skipped on the Speakers page counts as
///    dismissed. A voice that is simply missing can't be told apart from a
///    failed read or a voice-model switch, so it leaves the meeting to the
///    7-day fallback. A meeting with only You and already-known voices
///    has nothing to review and is done at once.
///
/// Foundation-pure apart from Core's frontmatter reader, so it is tested on
/// Markdown alone. Anything it can't read is `.unknown` and keeps the audio.
enum MeetingDontKeepAudioPolicy {
    enum Readiness: Equatable {
        case ready
        case transcriptNotFinal
        case speakersToName
        case unknown
    }

    /// The voice answers a decision relied on. The authoritative re-read under
    /// the transcript serializer may use only these, so a voice that appeared
    /// in between is `.unknown` rather than assumed named.
    struct VoiceAnswers: Equatable, Sendable {
        let checked: Set<UUID>
        let waiting: Set<UUID>
    }

    /// Transcripts bigger than this are never read whole for this decision;
    /// they wait for the fallback instead.
    static let maximumTranscriptBytes = 64 * 1024 * 1024
    private static let emptyTranscriptPlaceholder = "_No transcript captured._"

    /// The saved-voice ids `markdown` lists as waiting for a name, or nil when
    /// a waiting row has no readable id (the decision then stays `.unknown`).
    static func waitingVoiceIDs(in markdown: String) -> Set<UUID>? {
        guard let document = TranscriptFrontmatter.document(in: markdown) else { return nil }
        var ids = Set<UUID>()
        for row in speakerRows(in: document.lines) where row.source == "db_pending" {
            guard let id = row.dbID else { return nil }
            ids.insert(id)
        }
        return ids
    }

    static func readiness(
        markdown: String,
        transcriptURL: URL,
        expectedCaptureID: UUID,
        answers: VoiceAnswers,
        skippedCallKeys: Set<String>
    ) -> Readiness {
        guard let document = TranscriptFrontmatter.document(in: markdown) else { return .transcriptNotFinal }
        let values = document.values
        guard values["capture_type"]?.lowercased() == "meeting",
              TranscriptFrontmatter.captureID(in: values) == expectedCaptureID else {
            return .unknown
        }
        if values["microphone_audio_unusable"]?.lowercased() == "true" {
            return .transcriptNotFinal
        }
        guard hasTranscriptWords(in: document.body) else { return .transcriptNotFinal }

        let callKey = SpeakerReviewSkippedCalls.key(transcriptId: expectedCaptureID, transcriptURL: transcriptURL)
        if skippedCallKeys.contains(callKey) { return .ready }

        var waiting = Set<UUID>()
        for row in speakerRows(in: document.lines) where row.source == "db_pending" {
            guard let id = row.dbID else { return .unknown }
            waiting.insert(id)
        }
        guard waiting.isSubset(of: answers.checked) else { return .unknown }
        return waiting.isDisjoint(with: answers.waiting) ? .ready : .speakersToName
    }

    /// What the people database says about one waiting row's saved voice.
    enum SavedVoice: Equatable {
        /// The voice is still there, named or not: the row waits.
        case present
        /// Merged into a person with a name: answered.
        case gone
        /// Absent with no merge record, or the read failed: keep the audio.
        case unknown
    }

    /// One saved-voice read, before it is judged.
    enum SavedVoiceRead: Equatable {
        case found
        /// Absent, and merged into this survivor (nil name: unnamed).
        case mergedInto(survivorName: String?)
        /// Absent and merged, but the survivor couldn't be read.
        case survivorUnreadable
        /// Absent with no merge record.
        case noRecord
    }

    /// Absence alone never counts as answered: a failed query, the weak-voice
    /// cleanup and a voice-model switch (which carries only named people to
    /// the new database) all leave a waiting row's voice missing with nobody
    /// having named it. Only a merge into a named survivor does; a merge into
    /// another unnamed voice still waits on that voice.
    static func savedVoice(from read: SavedVoiceRead) -> SavedVoice {
        switch read {
        case .found:
            return .present
        case .mergedInto(let name):
            let isNamed = name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            return isNamed ? .gone : .present
        case .survivorUnreadable, .noRecord:
            return .unknown
        }
    }

    /// Of `ids`, the ones that still wait, or nil as soon as one can't be told.
    static func waitingSavedVoices(among ids: Set<UUID>, lookup: (UUID) -> SavedVoice) -> Set<UUID>? {
        var waiting = Set<UUID>()
        for id in ids {
            switch lookup(id) {
            case .present: waiting.insert(id)
            case .gone: continue
            case .unknown: return nil
            }
        }
        return waiting
    }

    /// The `## Transcript` (or older `## Full Transcript`) section has at least
    /// one line with words: a v2 row with text, or any other non-blank line
    /// that isn't the empty placeholder or the generator footer.
    static func hasTranscriptWords(in body: String) -> Bool {
        var inTranscript = false
        for rawLine in body.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line == "## Transcript" || line == "## Full Transcript" {
                inTranscript = true
                continue
            }
            guard inTranscript else { continue }
            if line.hasPrefix("## ") || line == "---" || line.hasPrefix("*Generated by ") { break }
            guard !line.isEmpty, line != emptyTranscriptPlaceholder else { continue }
            if let dialogue = TranscriptFrontmatterDialogue.parseLine(line) {
                if dialogue.text.contains(where: { $0.isLetter || $0.isNumber }) { return true }
                continue
            }
            if hasWords(afterLegacyLabelsIn: line) { return true }
        }
        return false
    }

    /// Older rows: `[MM:SS] [System/Ann] text` on one line, or a styled
    /// header (`**MM:SS**  [System/Ann]`, `**[MM:SS] [Mic/You]**`) with the
    /// text on the next line. Bold marks are dropped first; a line that is
    /// only a timestamp and a label has no words.
    private static let legacyRowPrefix = try? NSRegularExpression(
        pattern: #"^\s*(?:\[?[0-9]+(?::[0-9]+){1,2}\]?)?\s*(?:\[(?:Mic|System)/[^\]]*\])?\s*:?"#
    )

    private static func hasWords(afterLegacyLabelsIn rawLine: String) -> Bool {
        let line = rawLine.replacingOccurrences(of: "*", with: "")
        var rest = line
        if let regex = legacyRowPrefix,
           let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
           let range = Range(match.range, in: line) {
            rest = String(line[range.upperBound...])
        }
        return rest.contains { $0.isLetter || $0.isNumber }
    }

    struct SpeakerRow: Equatable {
        var dbID: UUID?
        var source: String?
    }

    /// Rows of the nested `speakers:` block (docs/capture-format.md); only the
    /// keys this decision needs. `lines` are the frontmatter lines.
    static func speakerRows(in lines: [String]) -> [SpeakerRow] {
        var rows: [SpeakerRow] = []
        var current: SpeakerRow?
        var inBlock = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let indent = line.prefix(while: { $0 == " " }).count
            if !inBlock {
                if indent == 0, trimmed == "speakers:" { inBlock = true }
                continue
            }
            if !trimmed.isEmpty, indent == 0 { break }
            var body = trimmed
            if body.hasPrefix("- ") {
                if let row = current { rows.append(row) }
                current = SpeakerRow()
                body = String(body.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
            guard current != nil else { continue }
            if let value = value(of: "db_id", in: body) {
                current?.dbID = UUID(uuidString: value)
            } else if let value = value(of: "source", in: body) {
                current?.source = value
            }
        }
        if let row = current { rows.append(row) }
        return rows
    }

    private static func value(of key: String, in body: String) -> String? {
        guard body.hasPrefix(key + ":") else { return nil }
        return body.dropFirst(key.count + 1)
            .trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }
}
