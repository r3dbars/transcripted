import CryptoKit
import Foundation

/// One piece of a capture that gets a meaning vector: a window of
/// neighboring meeting turns, a meeting's summary, or a dictation or writing
/// entry (long entries are split). Built from the word index's rows, so it
/// never reads capture files except for a meeting's title.
struct MeaningPassage: Equatable {
    struct Turn: Equatable {
        let speaker: String
        let start: Double
        let text: String
    }

    let kind: ContextKind
    let filename: String
    /// Dictation and writing entries only.
    let entryId: String?
    /// Order within the capture.
    let ordinal: Int
    /// Local calendar day used by date filters (the meeting's day, or the
    /// day file's date for entries).
    let date: String
    /// Stored meeting wall clock, or the entry's UTC capture time.
    let datetime: String
    /// The capture's real title for the document prompt, on the summary
    /// passage only; nil elsewhere and when the capture only has a generic
    /// title ("Meeting at 3:21 PM", "Quick notes").
    let title: String?
    /// The text that is embedded: `Speaker: words` lines for a meeting
    /// window, the summary prose, or the entry text.
    let text: String
    /// The meeting turns in the window, in order; empty for summaries and
    /// entries.
    let turns: [Turn]
    let isSummary: Bool
    let sourceAppName: String?
    let delivery: String?
    /// An entry's own listed title, shown in results; never embedded.
    var label: String? = nil

    var characterCount: Int { text.count }

    /// Names a vector: the same title and text always give the same hash,
    /// so an unchanged passage keeps its vector when its file is reindexed.
    var contentHash: Data {
        var hasher = SHA256()
        hasher.update(data: Data("passage-v\(MeaningPassageRules.version)".utf8))
        hasher.update(data: Data([0]))
        hasher.update(data: Data((title ?? "").utf8))
        hasher.update(data: Data([0]))
        hasher.update(data: Data(text.utf8))
        return Data(hasher.finalize())
    }

    var document: EmbeddingDocument { EmbeddingDocument(title: title, text: text) }
}

/// How captures are cut into passages, and the length rules that go with
/// them. Bump `version` when a rule changes so every passage is rebuilt.
enum MeaningPassageRules {
    static let version = 1
    /// A meeting window grows turn by turn until it holds this many words.
    static let meetingWindowWords = 80
    /// Entries, and single meeting turns, longer than this are split.
    static let splitWords = 160
    /// Shorter passages get no vector; word matching still finds them.
    static let minimumCharacters = 30
    /// Shorter passages lose up to `maxShortPenalty` similarity.
    static let shortCharacters = 80
    static let maxShortPenalty = 0.05

    /// 0.05 for an empty passage, falling to 0 at `shortCharacters`.
    static func shortPenalty(characters: Int) -> Double {
        maxShortPenalty * (1 - min(Double(max(0, characters)) / Double(shortCharacters), 1))
    }

    static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).count
    }

    /// `text` as is when it fits, otherwise consecutive pieces of at most
    /// `maxWords` words joined by single spaces.
    static func split(_ text: String, maxWords: Int = splitWords) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        guard words.count > maxWords else { return trimmed.isEmpty ? [] : [trimmed] }
        return stride(from: 0, to: words.count, by: maxWords).map {
            words[$0..<min($0 + maxWords, words.count)].joined(separator: " ")
        }
    }

    /// A title that names nothing in particular: empty, the filename, a
    /// clock-time title, or a placeholder such as "Quick notes".
    static func isGenericTitle(_ raw: String?, filename: String) -> Bool {
        guard let raw else { return true }
        let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty { return true }
        let lower = title.lowercased()
        if lower == filename.lowercased() || lower == TranscriptLoader.fallbackMeetingTitle(forFilename: filename).lowercased() {
            return true
        }
        let placeholder = #"^(\d{4}-\d{2}-\d{2}\s+)?(meeting|call|recording|quick notes?|voice (memo|note)|notes?|untitled|imported (audio|recording|video)|system audio|microphone|dictation|writing)(\s+at\s+.*)?$"#
        return lower.range(of: placeholder, options: .regularExpression) != nil
    }

    /// The title that goes into the document prompt, or nil.
    static func realTitle(_ candidates: [String?], filename: String) -> String? {
        for candidate in candidates where !isGenericTitle(candidate, filename: filename) {
            return candidate?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }
}

/// Builds passages from the word index's rows. Pure: no SQLite, no files.
enum MeaningPassageBuilder {
    struct MeetingTurn {
        let speaker: String
        let start: Double
        let text: String
    }

    struct Entry {
        let entryId: String
        /// The listed title (derived from the text or the clock).
        let title: String
        /// UTC capture time as stored.
        let createdAt: String
        let text: String
        let sourceAppName: String?
        let delivery: String?
    }

    /// The summary passage first (when the meeting has prose), then windows
    /// of neighboring turns of about `meetingWindowWords` words each. A turn
    /// longer than `splitWords` is cut into pieces that each stand alone.
    /// Passages under `minimumCharacters` are dropped.
    ///
    /// The title goes with the summary only. On every window it pulled each
    /// window toward the meeting's overall topic, so reworded questions about
    /// one moment found the right meeting less often; on the summary it
    /// changed nothing measurable.
    static func meeting(
        filename: String,
        date: String,
        datetime: String,
        title: String?,
        summary: String?,
        turns: [MeetingTurn]
    ) -> [MeaningPassage] {
        var passages: [MeaningPassage] = []
        func add(_ text: String, turns: [MeaningPassage.Turn], isSummary: Bool) {
            guard text.count >= MeaningPassageRules.minimumCharacters else { return }
            passages.append(MeaningPassage(
                kind: .meeting, filename: filename, entryId: nil, ordinal: passages.count, date: date,
                datetime: datetime, title: isSummary ? title : nil, text: text, turns: turns, isSummary: isSummary,
                sourceAppName: nil, delivery: nil
            ))
        }

        if let summary = summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            add(summary, turns: [], isSummary: true)
        }

        // Long monologues become several turns so nothing is cut off at the
        // embedder's length limit.
        let pieces: [MeaningPassage.Turn] = turns.flatMap { turn -> [MeaningPassage.Turn] in
            let speaker = turn.speaker.trimmingCharacters(in: .whitespacesAndNewlines)
            return MeaningPassageRules.split(turn.text).map {
                MeaningPassage.Turn(speaker: speaker.isEmpty ? "Unknown" : speaker, start: turn.start, text: $0)
            }
        }
        var low = 0
        while low < pieces.count {
            var high = low
            var words = 0
            while high < pieces.count, words < MeaningPassageRules.meetingWindowWords || high == low {
                words += MeaningPassageRules.wordCount(pieces[high].text)
                high += 1
            }
            let window = Array(pieces[low..<high])
            add(window.map { "\($0.speaker): \($0.text)" }.joined(separator: "\n"), turns: window, isSummary: false)
            low = high
        }
        return passages
    }

    /// Each entry as one passage, or several when it runs past `splitWords`.
    /// Entry titles are derived from the text or the clock, so none goes in
    /// the prompt.
    static func entries(kind: ContextKind, filename: String, date: String, entries: [Entry]) -> [MeaningPassage] {
        var passages: [MeaningPassage] = []
        for entry in entries {
            for piece in MeaningPassageRules.split(entry.text) where piece.count >= MeaningPassageRules.minimumCharacters {
                passages.append(MeaningPassage(
                    kind: kind, filename: filename, entryId: entry.entryId, ordinal: passages.count, date: date,
                    datetime: entry.createdAt, title: nil, text: piece, turns: [], isSummary: false,
                    sourceAppName: entry.sourceAppName, delivery: entry.delivery, label: entry.title
                ))
            }
        }
        return passages
    }
}
