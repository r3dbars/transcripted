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

    /// Each speaker of a meeting window with how many of its words are
    /// theirs, in order of first turn; empty for summaries and entries.
    var speakerWords: [(speaker: String, words: Int)] {
        var order: [String] = []
        var words: [String: Int] = [:]
        for turn in turns {
            if words[turn.speaker] == nil { order.append(turn.speaker) }
            words[turn.speaker, default: 0] += MeaningPassageRules.wordCount(turn.text)
        }
        return order.map { ($0, words[$0] ?? 0) }
    }

    private static let hashVersionPrefixBytes: [UInt8] = Array("passage-v\(MeaningPassageRules.version)".utf8)

    /// Names a vector: the same title and text always give the same hash,
    /// so an unchanged passage keeps its vector when its file is reindexed.
    var contentHash: Data {
        var hasher = SHA256()
        Self.hashVersionPrefixBytes.withUnsafeBytes { hasher.update(bufferPointer: $0) }
        var sep: UInt8 = 0
        withUnsafeBytes(of: &sep) { hasher.update(bufferPointer: $0) }
        if let title, !title.isEmpty {
            var mutableTitle = title
            mutableTitle.withUTF8 { hasher.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        }
        withUnsafeBytes(of: &sep) { hasher.update(bufferPointer: $0) }
        var mutableText = text
        mutableText.withUTF8 { hasher.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        return Data(hasher.finalize())
    }

    var document: EmbeddingDocument { EmbeddingDocument(title: title, text: text) }
}

/// How captures are cut into passages, and the length rules that go with
/// them. Bump `version` when a rule changes so every passage is rebuilt.
enum MeaningPassageRules {
    /// 2: a character budget next to the word limits, summaries split, and a
    /// meeting's tiny last window joins the one before it.
    static let version = 2
    /// A meeting window grows turn by turn until it holds this many words.
    static let meetingWindowWords = 80
    /// Entries, summaries, and single meeting turns longer than this are
    /// split.
    static let splitWords = 160
    /// Every passage also stays within this many characters (see `cost`),
    /// so text without spaces and long links or code are split too. The
    /// embedding process refuses inputs over 512 tokens: English runs about
    /// four characters a token, so 1,200 is under 300 tokens; Chinese and
    /// Japanese run about 0.63 tokens a character, so they count double and
    /// a piece holds at most 600 of them (under 400 tokens).
    static let splitCharacters = 1_200
    /// A run of this many characters with no space (a link, a key, code)
    /// counts double, since such text breaks into many small tokens.
    static let denseRunCharacters = 40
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
        var count = 0
        var inWord = false
        for byte in text.utf8 {
            if byte >= 0x80 {
                // Non-ASCII: fall back to Character.isWhitespace for Unicode whitespace accuracy.
                return wordCountUnicode(text)
            }
            let isSpace = byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0B || byte == 0x0C
            if isSpace {
                inWord = false
            } else if !inWord {
                inWord = true
                count += 1
            }
        }
        return count
    }

    private static func wordCountUnicode(_ text: String) -> Int {
        var count = 0
        var inWord = false
        for ch in text {
            if ch.isWhitespace {
                inWord = false
            } else if !inWord {
                inWord = true
                count += 1
            }
        }
        return count
    }

    /// Characters of scripts written without spaces between words (Han,
    /// kana, Hangul, Thai and their neighbors) take about one token each.
    static func isDense(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first?.value else { return false }
        switch scalar {
        case 0x0E00...0x0FFF, 0x1000...0x109F, 0x1100...0x11FF, 0x1780...0x17FF,
             0x2E80...0x9FFF, 0xA960...0xA97F, 0xAC00...0xD7AF, 0xF900...0xFAFF,
             0xFF00...0xFFEF, 0x20000...0x3FFFF:
            return true
        default:
            return false
        }
    }

    /// The character budget a word uses: one per character, two for a
    /// dense character, and two for every character of a run longer than
    /// `denseRunCharacters`.
    static func cost<S: StringProtocol>(word: S) -> Int {
        let long = word.count > denseRunCharacters
        return word.reduce(0) { $0 + (long || isDense($1) ? 2 : 1) }
    }

    /// Fast single-pass `(wordCount, cost)` for ASCII text, with exact Unicode
    /// fallback when any non-ASCII byte is present.
    static func wordCountAndCost(_ text: String) -> (words: Int, cost: Int) {
        var words = 0
        var totalCost = 0
        var runLen = 0
        for byte in text.utf8 {
            if byte >= 0x80 {
                let parts = text.split(whereSeparator: \.isWhitespace)
                let c = parts.reduce(max(0, parts.count - 1)) { $0 + cost(word: $1) }
                return (parts.count, c)
            }
            let isSpace = byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0B || byte == 0x0C
            if isSpace {
                if runLen > 0 {
                    totalCost += (runLen > denseRunCharacters ? runLen * 2 : runLen)
                    runLen = 0
                }
            } else {
                if runLen == 0 { words += 1 }
                runLen += 1
            }
        }
        if runLen > 0 {
            totalCost += (runLen > denseRunCharacters ? runLen * 2 : runLen)
        }
        if words > 1 { totalCost += words - 1 }
        return (words, totalCost)
    }

    /// The budget a whole text uses, spaces included.
    static func cost(_ text: String) -> Int {
        wordCountAndCost(text).cost
    }

    /// `text` as is when it fits, otherwise consecutive pieces of at most
    /// `maxWords` words and `maxCost` budget, joined by single spaces. A word
    /// over the budget on its own is cut by characters. A last piece under
    /// `minimumCharacters` joins the piece before it, so nothing is dropped.
    static func split(_ text: String, maxWords: Int = splitWords, maxCost: Int = splitCharacters) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let stats = wordCountAndCost(trimmed)
        if stats.words <= maxWords, stats.cost <= maxCost { return [trimmed] }
        let words = trimmed.split(whereSeparator: \.isWhitespace)

        var pieces: [String] = []
        var current: [Substring] = []
        var currentCost = 0
        func flush() {
            guard !current.isEmpty else { return }
            pieces.append(current.joined(separator: " "))
            current = []
            currentCost = 0
        }
        for word in words {
            for chunk in chunks(of: word, maxCost: maxCost) {
                let added = cost(word: chunk) + (current.isEmpty ? 0 : 1)
                if !current.isEmpty, current.count >= maxWords || currentCost + added > maxCost { flush() }
                currentCost += cost(word: chunk) + (current.isEmpty ? 0 : 1)
                current.append(chunk)
            }
        }
        flush()
        if pieces.count > 1, let last = pieces.last, last.count < minimumCharacters {
            pieces.removeLast()
            pieces[pieces.count - 1] += " " + last
        }
        return pieces
    }

    /// `word` whole when it fits the budget, else cut into runs that do.
    private static func chunks(of word: Substring, maxCost: Int) -> [Substring] {
        guard cost(word: word) > maxCost else { return [word] }
        // Inside a long run every character counts double.
        var result: [Substring] = []
        var start = word.startIndex
        var used = 0
        var index = word.startIndex
        while index < word.endIndex {
            if used + 2 > maxCost {
                result.append(word[start..<index])
                start = index
                used = 0
            }
            used += 2
            index = word.index(after: index)
        }
        if start < word.endIndex { result.append(word[start..<word.endIndex]) }
        return result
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

    /// The summary passages first (when the meeting has prose; a long
    /// summary is split like an entry), then windows of neighboring turns of
    /// about `meetingWindowWords` words, within `splitCharacters`. A turn
    /// longer than the split limits is cut into pieces that each stand
    /// alone. A last window under `minimumCharacters` joins the one before
    /// it; any other passage that short is dropped.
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

        for piece in MeaningPassageRules.split(summary ?? "") {
            add(piece, turns: [], isSummary: true)
        }

        // Long monologues become several turns so nothing is cut off at the
        // embedder's length limit.
        let pieces: [MeaningPassage.Turn] = turns.flatMap { turn -> [MeaningPassage.Turn] in
            let speaker = turn.speaker.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = speaker.isEmpty ? "Unknown" : speaker
            let budget = max(MeaningPassageRules.minimumCharacters, MeaningPassageRules.splitCharacters - line(label, "").count)
            return MeaningPassageRules.split(turn.text, maxCost: budget).map {
                MeaningPassage.Turn(speaker: label, start: turn.start, text: $0)
            }
        }
        var windows: [[MeaningPassage.Turn]] = []
        var low = 0
        while low < pieces.count {
            var high = low
            var words = 0
            var cost = 0
            while high < pieces.count, words < MeaningPassageRules.meetingWindowWords || high == low {
                let lineCost = MeaningPassageRules.cost(line(pieces[high].speaker, pieces[high].text)) + (high == low ? 0 : 1)
                if high > low, cost + lineCost > MeaningPassageRules.splitCharacters { break }
                words += MeaningPassageRules.wordCount(pieces[high].text)
                cost += lineCost
                high += 1
            }
            windows.append(Array(pieces[low..<high]))
            low = high
        }
        if windows.count > 1, let last = windows.last, text(of: last).count < MeaningPassageRules.minimumCharacters {
            windows.removeLast()
            windows[windows.count - 1] += last
        }
        for window in windows {
            add(text(of: window), turns: window, isSummary: false)
        }
        return passages
    }

    private static func line(_ speaker: String, _ text: String) -> String { "\(speaker): \(text)" }

    private static func text(of window: [MeaningPassage.Turn]) -> String {
        window.map { line($0.speaker, $0.text) }.joined(separator: "\n")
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
