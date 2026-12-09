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
