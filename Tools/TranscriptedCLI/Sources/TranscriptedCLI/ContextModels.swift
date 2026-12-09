import ArgumentParser
import Foundation

/// A failure found while running a command, such as a capture that isn't
/// there. Exits 1 without the usage block; `ValidationError` is for misuse.
struct CLIRuntimeError: Error, LocalizedError, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
    var errorDescription: String? { description }
}

enum CLIContextKind: String, ExpressibleByArgument, Codable {
    case all
    case meeting
    case dictation
    case writing

    /// Whether a query scoped to `self` covers artifacts of `kind`.
    func includes(_ kind: CLIContextKind) -> Bool {
        self == .all || self == kind
    }
}

struct CLIAgentTranscript: Codable {
    let version: String
    let recording: CLIAgentRecording
    let speakers: [CLIActorSpeaker]
    let utterances: [CLIUtterance]
}

struct CLIAgentRecording: Codable {
    let date: String
    let durationSeconds: Int

    enum CodingKeys: String, CodingKey {
        case date
        case durationSeconds = "duration_seconds"
    }
}

struct CLIActorSpeaker: Codable {
    let id: String
    let name: String
    let persistentSpeakerId: String?
    let wordCount: Int

    enum CodingKeys: String, CodingKey {
        case id, name
        case persistentSpeakerId = "persistent_speaker_id"
        case wordCount = "word_count"
    }
}

struct CLIUtterance: Codable {
    let start: Double
    let end: Double
    let speakerId: String
    let text: String

    enum CodingKeys: String, CodingKey {
        case start, end, text
        case speakerId = "speaker_id"
    }
}

struct CLIAgentDictationDay: Codable {
    let version: String
    let captureType: String
    let date: String
    let markdownFilename: String
    let entryCount: Int
    let wordCount: Int
    let entries: [CLIClientDictationEntry]

    enum CodingKeys: String, CodingKey {
        case version
        case captureType = "capture_type"
        case date
        case markdownFilename = "markdown_filename"
        case entryCount = "entry_count"
        case wordCount = "word_count"
        case entries
    }
}

struct CLIClientDictationEntry: Codable {
    let id: String
    let createdAt: String
    let title: String
    let text: String
    let sourceAppName: String
    let sourceAppBundleId: String?
    let delivery: String
    let wordCount: Int
    let characterCount: Int

    enum CodingKeys: String, CodingKey {
        case id
        case createdAt = "created_at"
        case title, text, delivery
        case sourceAppName = "source_app_name"
        case sourceAppBundleId = "source_app_bundle_id"
        case wordCount = "word_count"
        case characterCount = "character_count"
    }
}

/// Parsed writing day file (`Writing_<date>.md`).
struct CLIAgentWritingDay: Codable {
    let version: String
    let captureType: String
    let date: String
    let markdownFilename: String
    let entryCount: Int
    let wordCount: Int
    let acceptedWordCount: Int
    let entries: [CLIClientWritingEntry]

    enum CodingKeys: String, CodingKey {
        case version
        case captureType = "capture_type"
        case date
        case markdownFilename = "markdown_filename"
        case entryCount = "entry_count"
        case wordCount = "word_count"
        case acceptedWordCount = "accepted_word_count"
        case entries
    }
}

struct CLIClientWritingEntry: Codable {
    let id: String
    let createdAt: String
    let title: String
    let text: String
    let sourceAppName: String
    let sourceAppBundleId: String?
    let wordCount: Int
    let characterCount: Int
    let acceptedWordCount: Int

    enum CodingKeys: String, CodingKey {
        case id
        case createdAt = "created_at"
        case title, text
        case sourceAppName = "source_app_name"
        case sourceAppBundleId = "source_app_bundle_id"
        case wordCount = "word_count"
        case characterCount = "character_count"
        case acceptedWordCount = "accepted_word_count"
    }
}

struct CLIWritingDaySummary: Codable {
    let filename: String
    let date: String
    let datetime: String
    let entryCount: Int
    let wordCount: Int
    let acceptedWordCount: Int
    let titles: [String]
    let sourceApps: [String]

    enum CodingKeys: String, CodingKey {
        case filename, date, datetime, titles
        case entryCount = "entry_count"
        case wordCount = "word_count"
        case acceptedWordCount = "accepted_word_count"
        case sourceApps = "source_apps"
    }
}

/// `read-writing --json` output. Separate from `CLIReadMarkdownDocument`
/// because writing entries carry `accepted_word_count` and no `delivery`.
struct CLIReadWritingDocument: Codable {
    let kind: CLIContextKind
    let filename: String
    let entryId: String?
    let markdown: String
    let date: String
    let entries: [CLIClientWritingEntry]

    enum CodingKeys: String, CodingKey {
        case kind, filename, markdown, date, entries
        case entryId = "entry_id"
    }
}

struct CLIContextItem: Codable {
    let kind: CLIContextKind
    let title: String
    let filename: String
    let entryId: String?
    let date: String
    let datetime: String
    let preview: String
    let wordCount: Int
    let speakers: [String]?
    let sourceAppName: String?
    let delivery: String?

    enum CodingKeys: String, CodingKey {
        case kind, title, filename, date, datetime, preview, speakers, delivery
        case entryId = "entry_id"
        case wordCount = "word_count"
        case sourceAppName = "source_app_name"
    }
}

struct CLIDictationDaySummary: Codable {
    let filename: String
    let date: String
    let datetime: String
    let entryCount: Int
    let wordCount: Int
    let titles: [String]
    let sourceApps: [String]

    enum CodingKeys: String, CodingKey {
        case filename, date, datetime, titles
        case entryCount = "entry_count"
        case wordCount = "word_count"
        case sourceApps = "source_apps"
    }
}

struct CLIReadMarkdownDocument: Codable {
    let kind: CLIContextKind
    let filename: String
    let entryId: String?
    let markdown: String
    let recording: CLIAgentRecording?
    let speakers: [CLIActorSpeaker]?
    let utterances: [CLIUtterance]?
    let date: String?
    let entries: [CLIClientDictationEntry]?

    init(
        kind: CLIContextKind,
        filename: String,
        entryId: String?,
        markdown: String,
        recording: CLIAgentRecording? = nil,
        speakers: [CLIActorSpeaker]? = nil,
        utterances: [CLIUtterance]? = nil,
        date: String? = nil,
        entries: [CLIClientDictationEntry]? = nil
    ) {
        self.kind = kind
        self.filename = filename
        self.entryId = entryId
        self.markdown = markdown
        self.recording = recording
        self.speakers = speakers
        self.utterances = utterances
        self.date = date
        self.entries = entries
    }

    enum CodingKeys: String, CodingKey {
        case kind, filename, markdown, recording, speakers, utterances, date, entries
        case entryId = "entry_id"
    }
}

struct CLIContextResultsDocument: Codable {
    let results: [CLIContextItem]
    let searchedDirectories: [String]?
    let hint: String?
    let notes: [String]?

    enum CodingKeys: String, CodingKey {
        case results, hint, notes
        case searchedDirectories = "searched_directories"
    }
}

extension JSONEncoder {
    static let contextPretty: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()
}

/// Parses the recent feed's mixed datetime strings into instants: ISO 8601
/// with a zone (dictation, writing), or a zoneless local wall-clock time
/// (meetings), read in `timeZone`. Uses a fast byte-level integer path and
/// falls back lazily to Foundation formatters for DST boundaries or unusual forms.
struct CLIContextInstantParser {
    private final class FallbackFormatters {
        let timeZone: TimeZone
        lazy var zoned: [ISO8601DateFormatter] = ([
            [.withInternetDateTime, .withFractionalSeconds], [.withInternetDateTime],
        ] as [ISO8601DateFormatter.Options]).map {
            let f = ISO8601DateFormatter()
            f.formatOptions = $0
            return f
        }
        lazy var local: [DateFormatter] = ["yyyy-MM-dd'T'HH:mm:ssZ", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm"].map {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.calendar = Calendar(identifier: .gregorian)
            f.timeZone = timeZone
            f.dateFormat = $0
            return f
        }
        init(timeZone: TimeZone) { self.timeZone = timeZone }
    }

    private let timeZone: TimeZone
    private let fallback: FallbackFormatters

    init(timeZone: TimeZone) {
        self.timeZone = timeZone
        self.fallback = FallbackFormatters(timeZone: timeZone)
    }

    func date(from value: String) -> Date? {
        if let fast = parseFast(value) { return fast }
        for f in fallback.zoned { if let d = f.date(from: value) { return d } }
        for f in fallback.local { if let d = f.date(from: value) { return d } }
        return nil
    }

    private func parseFast(_ value: String) -> Date? {
        guard let result = value.utf8.withContiguousStorageIfAvailable({ Self.parseFastBytes($0, timeZone: timeZone) }) else {
            let copy = Array(value.utf8)
            return copy.withUnsafeBufferPointer { Self.parseFastBytes($0, timeZone: timeZone) }
        }
        return result
    }

    private static func parseFastBytes(_ bytes: UnsafeBufferPointer<UInt8>, timeZone: TimeZone) -> Date? {
        let n = bytes.count
        guard n >= 16,
              bytes[4] == 0x2D, bytes[7] == 0x2D,
              bytes[10] == 0x54, bytes[13] == 0x3A else { return nil }
        func digits(_ start: Int, _ count: Int) -> Int64? {
            var v: Int64 = 0
            for i in start..<(start + count) {
                let b = bytes[i]
                guard b >= 0x30 && b <= 0x39 else { return nil }
                v = v * 10 + Int64(b - 0x30)
            }
            return v
        }
        guard let year = digits(0, 4),
              let month = digits(5, 2), (1...12).contains(month),
              let day = digits(8, 2), (1...31).contains(day),
              let hour = digits(11, 2), (0...23).contains(hour),
              let minute = digits(14, 2), (0...59).contains(minute) else { return nil }
        let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
        let maxDay: Int64 = month == 2 ? (isLeap ? 29 : 28) : ((month == 4 || month == 6 || month == 9 || month == 11) ? 30 : 31)
        guard day <= maxDay else { return nil }

        var cursor = 16
        var second: Int64 = 0
        if cursor < n, bytes[cursor] == 0x3A {
            guard cursor + 3 <= n, let s = digits(cursor + 1, 2), (0...59).contains(s) else { return nil }
            second = s
            cursor += 3
        } else if cursor != n {
            return nil
        }

        var fraction: Double = 0
        if cursor < n, bytes[cursor] == 0x2E {
            cursor += 1
            var scale = 0.1
            var fracCount = 0
            while cursor < n, bytes[cursor] >= 0x30 && bytes[cursor] <= 0x39 {
                if fracCount < 9 {
                    fraction += Double(bytes[cursor] - 0x30) * scale
                    scale *= 0.1
                }
                fracCount += 1
                cursor += 1
            }
            guard fracCount > 0 else { return nil }
            // Zoneless fractional seconds aren't in the local formatter set; let fallback decide.
            guard cursor < n else { return nil }
        }

        let y = year - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146_097 + doe - 719_468
        let wallSeconds = days * 86_400 + hour * 3_600 + minute * 60 + second

        if cursor == n {
            // Zoneless local wall-clock time: resolve against `timeZone`; fall
            // back to Foundation whenever a DST transition falls within +-2 h.
            let guess = TimeInterval(wallSeconds)
            let off1 = timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: guess))
            let candidate = TimeInterval(wallSeconds - Int64(off1))
            let offAt = timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: candidate))
            let offBefore = timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: candidate - 7_200))
            let offAfter = timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: candidate + 7_200))
            guard offAt == off1, offBefore == off1, offAfter == off1 else { return nil }
            return Date(timeIntervalSince1970: candidate)
        }

        let tzByte = bytes[cursor]
        if tzByte == 0x5A, cursor + 1 == n {
            return Date(timeIntervalSince1970: TimeInterval(wallSeconds) + fraction)
        }
        guard tzByte == 0x2B || tzByte == 0x2D else { return nil }
        let sign: Int64 = tzByte == 0x2B ? 1 : -1
        let rem = n - cursor - 1
        let tzHours: Int64
        let tzMinutes: Int64
        if rem == 5, bytes[cursor + 3] == 0x3A, let h = digits(cursor + 1, 2), let m = digits(cursor + 4, 2) {
            tzHours = h; tzMinutes = m
        } else if rem == 4, let h = digits(cursor + 1, 2), let m = digits(cursor + 3, 2) {
            tzHours = h; tzMinutes = m
        } else {
            return nil
        }
        guard (0...23).contains(tzHours), (0...59).contains(tzMinutes) else { return nil }
        let offsetSeconds = sign * (tzHours * 3_600 + tzMinutes * 60)
        return Date(timeIntervalSince1970: TimeInterval(wallSeconds - offsetSeconds) + fraction)
    }
}
