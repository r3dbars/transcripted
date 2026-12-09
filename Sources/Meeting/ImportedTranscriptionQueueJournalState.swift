import Foundation

enum ImportedTranscriptionQueueJournalPhase: String, Codable, Equatable, Sendable {
    case queued
    case active
    case transcriptCommitted
    case scratchCleanupPending
}

enum ImportedTranscriptionQueueJournalRecoveryAction: Equatable {
    case replayTranscription
    case cleanScratch
    case handOffScratch
}

struct ImportedTranscriptionQueueJournalOwner: Codable, Equatable, Sendable {
    let processIdentifier: Int32
    let claimedAt: Date
}

struct ImportedTranscriptionQueueJournalRecord: Codable, Equatable, Sendable {
    let id: UUID
    let audioFilename: String
    let recordingDate: Date
    let enqueuedAt: Date
    let sttModelRawValue: String
    let languageRawValue: String
    /// Hex SHA-256 of the imported source file's bytes, so speaker confirmations
    /// from re-imports of the same audio count once. Nil in journals written
    /// before this field existed. Local only: never logged or sent.
    let sourceContentKey: String?
    /// The title the import gave the meeting (the source file's name), so a
    /// job recovered after a quit keeps it. Nil in journals written before
    /// this field existed. Local only: never logged or sent.
    let suggestedTitle: String?
    var phase: ImportedTranscriptionQueueJournalPhase
    var owner: ImportedTranscriptionQueueJournalOwner?

    init(
        id: UUID,
        audioFilename: String,
        recordingDate: Date,
        enqueuedAt: Date,
        sttModelRawValue: String,
        languageRawValue: String = "auto",
        sourceContentKey: String? = nil,
        suggestedTitle: String? = nil,
        phase: ImportedTranscriptionQueueJournalPhase = .queued,
        owner: ImportedTranscriptionQueueJournalOwner? = nil
    ) {
        self.id = id
        self.audioFilename = audioFilename
        self.recordingDate = recordingDate
        self.enqueuedAt = enqueuedAt
        self.sttModelRawValue = sttModelRawValue
        self.languageRawValue = languageRawValue
        self.sourceContentKey = sourceContentKey
        self.suggestedTitle = suggestedTitle
        self.phase = phase
        self.owner = owner
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case audioFilename
        case recordingDate
        case enqueuedAt
        case sttModelRawValue
        case languageRawValue
        case sourceContentKey
        case suggestedTitle
        case phase
        case owner
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        audioFilename = try values.decode(String.self, forKey: .audioFilename)
        recordingDate = try values.decode(Date.self, forKey: .recordingDate)
        enqueuedAt = try values.decode(Date.self, forKey: .enqueuedAt)
        sttModelRawValue = try values.decode(String.self, forKey: .sttModelRawValue)
        languageRawValue = try values.decodeIfPresent(String.self, forKey: .languageRawValue) ?? "auto"
        sourceContentKey = try values.decodeIfPresent(String.self, forKey: .sourceContentKey)
        suggestedTitle = try values.decodeIfPresent(String.self, forKey: .suggestedTitle)
        phase = try values.decodeIfPresent(
            ImportedTranscriptionQueueJournalPhase.self,
            forKey: .phase
        ) ?? .queued
        owner = try values.decodeIfPresent(
            ImportedTranscriptionQueueJournalOwner.self,
            forKey: .owner
        )
    }

    /// The title a recovered job uses: the import's own, or the generic
    /// "Imported audio" for journals that didn't keep one.
    var recoveredTitle: String {
        let title = suggestedTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? Self.fallbackTitle : title
    }

    static let fallbackTitle = "Imported audio"
}

enum ImportedTranscriptionQueueJournalError: Error {
    case audioOutsideScratchDirectory
    case claimFailed
    case journalMissing
}
