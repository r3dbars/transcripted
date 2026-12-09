import Foundation

// MARK: - Transcript Context Types

struct AgentTranscript: Codable {
    let version: String
    let recording: AgentRecording
    let speakers: [AgentSpeaker]
    let utterances: [AgentUtterance]
}

struct AgentRecording: Codable {
    let date: String
    let durationSeconds: Int
    let droppedSegments: Int
    let engines: AgentEngines

    enum CodingKeys: String, CodingKey {
        case date
        case durationSeconds = "duration_seconds"
        case droppedSegments = "dropped_segments"
        case engines
    }
}

struct AgentEngines: Codable {
    let stt: String
    let diarization: String
    /// Left out of the JSON for transcripts that don't record one.
    let voiceprintModel: String?

    enum CodingKeys: String, CodingKey {
        case stt
        case diarization
        case voiceprintModel = "voiceprint_model"
    }
}

struct AgentSpeaker: Codable {
    let id: String
    let persistentSpeakerId: String?
    let name: String
    let confidence: String?
    let wordCount: Int
    let speakingSeconds: Double

    enum CodingKeys: String, CodingKey {
        case id
        case persistentSpeakerId = "persistent_speaker_id"
        case name
        case confidence
        case wordCount = "word_count"
        case speakingSeconds = "speaking_seconds"
    }
}

struct AgentUtterance: Codable {
    let start: Double
    let end: Double
    let speakerId: String
    let text: String

    enum CodingKeys: String, CodingKey {
        case start, end
        case speakerId = "speaker_id"
        case text
    }
}

struct AgentDictationDay: Codable {
    let version: String
    let captureType: String
    let date: String
    let markdownFilename: String
    let entryCount: Int
    let wordCount: Int
    let entries: [AgentDictationEntry]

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

struct AgentDictationEntry: Codable {
    let id: String
    var createdAt: String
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
        case title
        case text
        case sourceAppName = "source_app_name"
        case sourceAppBundleId = "source_app_bundle_id"
        case delivery
        case wordCount = "word_count"
        case characterCount = "character_count"
    }
}

/// A parsed writing day file (`Writing_<YYYY-MM-dd>.md`): what the user wrote
/// with the Transcripted keyboard, one entry per app/idle-gap segment.
struct AgentWritingDay: Codable {
    let version: String
    let captureType: String
    let date: String
    let formatVersion: Int?
    let markdownFilename: String
    let entryCount: Int
    let wordCount: Int
    let acceptedWordCount: Int
    let entries: [AgentWritingEntry]

    enum CodingKeys: String, CodingKey {
        case version
        case captureType = "capture_type"
        case date
        case formatVersion = "format_version"
        case markdownFilename = "markdown_filename"
        case entryCount = "entry_count"
        case wordCount = "word_count"
        case acceptedWordCount = "accepted_word_count"
        case entries
    }
}

struct AgentWritingEntry: Codable {
    let id: String
    var createdAt: String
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
        case title
        case text
        case sourceAppName = "source_app_name"
        case sourceAppBundleId = "source_app_bundle_id"
        case wordCount = "word_count"
        case characterCount = "character_count"
        case acceptedWordCount = "accepted_word_count"
    }
}

// MARK: - MCP Response Types

struct GroupedSearchResult: Codable {
    var results: [MeetingSearchGroup]
    let totalMeetingsMatched: Int
    let truncated: Bool

    enum CodingKeys: String, CodingKey {
        case results
        case totalMeetingsMatched = "total_meetings_matched"
        case truncated
    }
}

struct MeetingSearchGroup: Codable {
    var meetingTitle: String
    let meetingDate: String
    let meetingDateTime: String
    let filename: String
    let snippets: [SearchSnippet]
    /// Best cosine similarity for a meaning match; nil for word matches.
    var score: Double? = nil

    enum CodingKeys: String, CodingKey {
        case meetingTitle = "meeting_title"
        case meetingDate = "meeting_date"
        case meetingDateTime = "meeting_datetime"
        case filename
        case snippets
        case score
    }
}

struct SearchSnippet: Codable {
    let speaker: String
    let speakerId: String?
    let timestamp: String
    let text: String

    enum CodingKeys: String, CodingKey {
        case speaker
        case speakerId = "speaker_id"
        case timestamp
        case text
    }
}

struct SpeakerHistoryResult: Codable {
    let queriedName: String
    let matchedName: String
    let persistentSpeakerId: String?
    let meetingCount: Int
    let totalWordCount: Int
    let totalSpeakingSeconds: Double
    let meetings: [SpeakerMeeting]

    enum CodingKeys: String, CodingKey {
        case queriedName = "queried_name"
        case matchedName = "matched_name"
        case persistentSpeakerId = "persistent_speaker_id"
        case meetingCount = "meeting_count"
        case totalWordCount = "total_word_count"
        case totalSpeakingSeconds = "total_speaking_seconds"
        case meetings
    }
}

struct SpeakerMeeting: Codable {
    let filename: String
    let speakerName: String
    let persistentSpeakerId: String?
    let wordCount: Int
    let speakingSeconds: Double
    let meetingDate: String
    let meetingDurationSeconds: Int
    let meetingSpeakerCount: Int
    let previewSnippet: String

    enum CodingKeys: String, CodingKey {
        case filename
        case speakerName = "speaker_name"
        case persistentSpeakerId = "persistent_speaker_id"
        case wordCount = "word_count"
        case speakingSeconds = "speaking_seconds"
        case meetingDate = "meeting_date"
        case meetingDurationSeconds = "meeting_duration_seconds"
        case meetingSpeakerCount = "meeting_speaker_count"
        case previewSnippet = "preview_snippet"
    }
}

struct MeetingSummary: Codable {
    let filename: String
    let date: String
    var datetime: String
    let durationSeconds: Int
    let speakerCount: Int
    let wordCount: Int
    var speakers: [MeetingSpeaker]
    var title: String?

    enum CodingKeys: String, CodingKey {
        case filename, date, datetime, title
        case durationSeconds = "duration_seconds"
        case speakerCount = "speaker_count"
        case wordCount = "word_count"
        case speakers
    }
}

struct MeetingSpeaker: Codable {
    let name: String
    let persistentSpeakerId: String?
    let wordCount: Int
    let speakingSeconds: Double

    enum CodingKeys: String, CodingKey {
        case name
        case persistentSpeakerId = "persistent_speaker_id"
        case wordCount = "word_count"
        case speakingSeconds = "speaking_seconds"
    }
}

enum ContextKind: String, Codable {
    case meeting
    case dictation
    case writing
    case all

    /// Whether a query scoped to `self` covers artifacts of `kind`.
    func includes(_ kind: ContextKind) -> Bool {
        self == .all || self == kind
    }
}

struct DictationDaySummary: Codable {
    let filename: String
    let date: String
    var datetime: String
    let entryCount: Int
    let wordCount: Int
    let sourceApps: [String]
    let titles: [String]

    enum CodingKeys: String, CodingKey {
        case filename, date, datetime, titles
        case entryCount = "entry_count"
        case wordCount = "word_count"
        case sourceApps = "source_apps"
    }
}

struct WritingDaySummary: Codable {
    let filename: String
    let date: String
    var datetime: String
    let entryCount: Int
    let wordCount: Int
    let acceptedWordCount: Int
    let sourceApps: [String]
    let titles: [String]

    enum CodingKeys: String, CodingKey {
        case filename, date, datetime, titles
        case entryCount = "entry_count"
        case wordCount = "word_count"
        case acceptedWordCount = "accepted_word_count"
        case sourceApps = "source_apps"
    }
}

/// The `search` reply. `results` is one ranked list: meaning plus words in
/// `hybrid` when vectors exist, word matches in `lexical` (and in `hybrid`
/// without vectors), meaning matches in `semantic`.
struct ContextSearchResult: Codable {
    var results: [ContextSearchGroup]
    let totalItemsMatched: Int
    let truncated: Bool
    /// What actually ran: "hybrid", "lexical" or "semantic".
    var modeUsed: String = SearchMode.lexical.rawValue
    /// True only when meaning vectors were used for this reply.
    var semanticReady: Bool = false
    /// "strong", "weak" or "none": how good the top match is.
    var matchQuality: String = SearchMatchQuality.none.rawValue
    var note: String? = nil
    /// The content words that were searched.
    var queryTerms: [String] = []
    /// Query terms that appear in no capture in scope.
    var missingTerms: [String] = []
    /// "embedded/total" passages while the meaning index is being built.
    var semanticProgress: String? = nil
    /// The resolved date filter, echoed when one was given.
    var dateRange: ResolvedDateRange? = nil
    /// Argument adjustments worth telling the caller about (a capped count).
    var notices: [String]? = nil

    enum CodingKeys: String, CodingKey {
        case results
        case dateRange = "date_range"
        case notices
        case totalItemsMatched = "total_items_matched"
        case truncated
        case modeUsed = "mode_used"
        case semanticReady = "semantic_ready"
        case matchQuality = "match_quality"
        case note
        case queryTerms = "query_terms"
        case missingTerms = "missing_terms"
        case semanticProgress = "semantic_progress"
    }
}

enum SearchMatchQuality: String, Codable {
    case strong
    case weak
    case none
}

/// How an item was found: by its words or only by meaning.
enum SearchMatchKind: String, Codable {
    case words
    case meaning
}

struct ContextSearchGroup: Codable {
    let kind: ContextKind
    var title: String
    let filename: String
    let entryId: String?
    let date: String
    /// Rewritten to local time with an offset before the reply is encoded.
    var datetime: String
    var snippets: [ContextSearchSnippet]
    /// 0 to 1. Word search: weighted share of the query's content words found
    /// together in the best passage. Meaning ranking: similarity plus 0.10 x
    /// the share of query words in the best passage (similarity alone in
    /// `semantic`), capped at 1.
    var score: Double? = nil
    var match: SearchMatchKind? = nil
    var matchedTerms: [String]? = nil
    /// Meaning similarity (0 to 1) of the item's best passage, when the
    /// meaning index ranked it.
    var similarity: Double? = nil

    enum CodingKeys: String, CodingKey {
        case kind, title, filename, date, datetime, snippets, score, match, similarity
        case entryId = "entry_id"
        case matchedTerms = "matched_terms"
    }
}

struct ContextSearchSnippet: Codable {
    var text: String
    let speaker: String?
    let speakerId: String?
    let timestamp: String?
    let sourceAppName: String?
    let delivery: String?
    /// True when `text` is a cut of a longer line or entry (see
    /// `SearchSnippetWindow`); omitted otherwise.
    var truncated: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case text, speaker, timestamp, delivery, truncated
        case speakerId = "speaker_id"
        case sourceAppName = "source_app_name"
    }
}

struct RecentContextResult: Codable {
    var items: [RecentContextItem]
    /// The resolved date filter, when one was given.
    var dateRange: ResolvedDateRange? = nil
    /// Adjustments made to the arguments (for example a capped count).
    var notices: [String]? = nil

    enum CodingKeys: String, CodingKey {
        case items, notices
        case dateRange = "date_range"
    }
}

struct RecentContextItem: Codable {
    let kind: ContextKind
    var title: String
    let filename: String
    let entryId: String?
    let date: String
    var datetime: String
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

// MARK: - Person Profile

struct PersonProfile: Codable {
    let name: String
    let persistentSpeakerId: String?
    let meetingCount: Int
    let totalWordCount: Int
    let totalSpeakingMinutes: Double
    let firstSeen: String
    let lastSeen: String
    let frequentCoSpeakers: [String]
    let recentMeetings: [PersonMeetingEntry]
    let representativeQuotes: [String]

    enum CodingKeys: String, CodingKey {
        case name
        case persistentSpeakerId = "persistent_speaker_id"
        case meetingCount = "meeting_count"
        case totalWordCount = "total_word_count"
        case totalSpeakingMinutes = "total_speaking_minutes"
        case firstSeen = "first_seen"
        case lastSeen = "last_seen"
        case frequentCoSpeakers = "frequent_co_speakers"
        case recentMeetings = "recent_meetings"
        case representativeQuotes = "representative_quotes"
    }
}

struct PersonMeetingEntry: Codable {
    let filename: String
    let date: String
    let wordCount: Int
    let speakingMinutes: Double
    let otherSpeakers: [String]

    enum CodingKeys: String, CodingKey {
        case filename, date
        case wordCount = "word_count"
        case speakingMinutes = "speaking_minutes"
        case otherSpeakers = "other_speakers"
    }
}

// MARK: - Status / Empty Results

struct StatusResult: Codable {
    let serverVersion: String
    /// The current time, local ISO 8601 with offset.
    let now: String
    /// IANA zone id, e.g. `America/Chicago`.
    let timeZone: String
    /// Today's local calendar day, `YYYY-MM-DD`.
    let today: String
    /// Newest capture of each kind, local ISO 8601 with offset; nil when none.
    let newestMeeting: String?
    let newestDictation: String?
    let newestWriting: String?
    /// `ready`, `indexing`, `model_not_installed` or `unavailable` (see
    /// `MeaningState`).
    let semanticSearch: String
    /// One plain sentence about meaning search.
    var semanticSearchDetail: String? = nil
    /// "embedded/total" passages while indexing.
    var semanticProgress: String? = nil
    var enabledSources: MCPSearchSourcesConfig? = nil
    let meetingDirectories: [String]
    let dictationDirectories: [String]
    let writingDirectories: [String]
    let resolutionSource: String
    let legacyFallbackAppended: Bool
    let indexDirectory: String
    let indexedMeetings: Int
    let indexedDictationDays: Int
    let indexedDictationEntries: Int
    let indexedWritingDays: Int
    let indexedWritingEntries: Int

    enum CodingKeys: String, CodingKey {
        case serverVersion = "server_version"
        case now
        case timeZone = "time_zone"
        case today
        case newestMeeting = "newest_meeting"
        case newestDictation = "newest_dictation"
        case newestWriting = "newest_writing"
        case semanticSearch = "semantic_search"
        case semanticSearchDetail = "semantic_search_detail"
        case semanticProgress = "semantic_progress"
        case enabledSources = "enabled_sources"
        case meetingDirectories = "meeting_directories"
        case dictationDirectories = "dictation_directories"
        case writingDirectories = "writing_directories"
        case resolutionSource = "resolution_source"
        case legacyFallbackAppended = "legacy_fallback_appended"
        case indexDirectory = "index_directory"
        case indexedMeetings = "indexed_meetings"
        case indexedDictationDays = "indexed_dictation_days"
        case indexedDictationEntries = "indexed_dictation_entries"
        case indexedWritingDays = "indexed_writing_days"
        case indexedWritingEntries = "indexed_writing_entries"
    }
}

/// A resolved date filter echoed back in replies as `date_range`: local
/// `YYYY-MM-DD` days, both inclusive; a missing end is open.
struct ResolvedDateRange: Codable, Equatable {
    let from: String?
    let to: String?
}

/// Payload returned when a query tool matches nothing: where the server
/// looked, what is indexed, and what to try next. Only the counts relevant to
/// the tool are populated; nil fields are omitted from the JSON.
struct EmptyQueryResult: Codable {
    let searchedDirectories: [String]
    let indexedMeetings: Int?
    let indexedDictationDays: Int?
    let indexedDictationEntries: Int?
    var indexedWritingDays: Int? = nil
    var indexedWritingEntries: Int? = nil
    let hint: String
    /// The resolved date filter, when one was given.
    var dateRange: ResolvedDateRange? = nil

    enum CodingKeys: String, CodingKey {
        case dateRange = "date_range"
        case searchedDirectories = "searched_directories"
        case indexedMeetings = "indexed_meetings"
        case indexedDictationDays = "indexed_dictation_days"
        case indexedDictationEntries = "indexed_dictation_entries"
        case indexedWritingDays = "indexed_writing_days"
        case indexedWritingEntries = "indexed_writing_entries"
        case hint
    }
}

// MARK: - Bounded Reads (read_meeting / read_dictation pagination)

/// Paginated window over a meeting transcript, returned when the caller asks
/// for one (offset/limit) or when the raw markdown would exceed the read
/// character budget. Frontmatter metadata is preserved; the dialogue is
/// bounded to the requested utterance window.
struct MeetingTranscriptPage: Codable {
    let filename: String
    let frontmatter: String?
    let totalUtterances: Int
    let offset: Int
    let returned: Int
    let truncated: Bool
    let nextOffset: Int?
    let hint: String
    let utterances: [MeetingTranscriptPageUtterance]
    /// The meeting's start, local ISO 8601 with offset.
    var datetime: String? = nil
    /// Adjustments made to the arguments (for example a capped limit).
    var notices: [String]? = nil

    enum CodingKeys: String, CodingKey {
        case filename, frontmatter, offset, returned, truncated, hint, utterances, datetime, notices
        case totalUtterances = "total_utterances"
        case nextOffset = "next_offset"
    }
}

struct MeetingTranscriptPageUtterance: Codable {
    let start: Double
    let end: Double
    let speaker: String
    let speakerId: String
    let text: String

    enum CodingKeys: String, CodingKey {
        case start, end, speaker, text
        case speakerId = "speaker_id"
    }
}

/// Paginated window over a dictation day's entries, mirroring
/// `MeetingTranscriptPage` for `read_dictation` reads without an entry_id.
struct DictationDayPage: Codable {
    let filename: String
    let date: String
    let totalEntries: Int
    let offset: Int
    let returned: Int
    let truncated: Bool
    let nextOffset: Int?
    let hint: String
    let entries: [AgentDictationEntry]
    /// Adjustments made to the arguments (for example a capped limit).
    var notices: [String]? = nil

    enum CodingKeys: String, CodingKey {
        case filename, date, offset, returned, truncated, hint, entries, notices
        case totalEntries = "total_entries"
        case nextOffset = "next_offset"
    }
}

/// Paginated window over a writing day's entries, same shape as
/// `DictationDayPage`, for `read_writing` reads without an entry_id.
struct WritingDayPage: Codable {
    let filename: String
    let date: String
    let totalEntries: Int
    let offset: Int
    let returned: Int
    let truncated: Bool
    let nextOffset: Int?
    let hint: String
    let entries: [AgentWritingEntry]
    /// Adjustments made to the arguments (for example a capped limit).
    var notices: [String]? = nil

    enum CodingKeys: String, CodingKey {
        case filename, date, offset, returned, truncated, hint, entries, notices
        case totalEntries = "total_entries"
        case nextOffset = "next_offset"
    }
}

// MARK: - Errors

enum MCPIndexError: Error, LocalizedError {
    case databaseOpenFailed(String)
    case databaseCorrupt
    case queryFailed(String)
    case fileNotReadable(String)

    var errorDescription: String? {
        switch self {
        case .databaseOpenFailed(let msg): return "Failed to open index database: \(msg)"
        case .databaseCorrupt: return "Index database is corrupt and will be rebuilt"
        case .queryFailed(let msg): return "Query failed: \(msg)"
        case .fileNotReadable(let path): return "Cannot read file: \(path)"
        }
    }
}

/// Thrown by `TranscriptIndex.reconcile` when the pass finished but some files
/// failed to index. The index is still usable; every other file was indexed.
struct MCPReconcileFileFailures: Error, LocalizedError {
    let failedFileCount: Int
    let firstFailure: Error

    var errorDescription: String? {
        "\(failedFileCount) file(s) failed to index: \(firstFailure.localizedDescription)"
    }
}
