import Foundation

// MARK: - Data Models

/// Metadata for a recording session
public struct RecordingMetadata: Identifiable {
    public let id: String
    public let date: Date
    public let durationSeconds: Int
    public let wordCount: Int
    public let speakerCount: Int
    public let processingTimeMs: Int
    public let transcriptPath: String?
    public let title: String?

    public init(
        id: String = UUID().uuidString,
        date: Date,
        durationSeconds: Int,
        wordCount: Int = 0,
        speakerCount: Int = 0,
        processingTimeMs: Int = 0,
        transcriptPath: String? = nil,
        title: String? = nil
    ) {
        self.id = id
        self.date = date
        self.durationSeconds = durationSeconds
        self.wordCount = wordCount
        self.speakerCount = speakerCount
        self.processingTimeMs = processingTimeMs
        self.transcriptPath = transcriptPath
        self.title = title
    }

    /// Format duration as "Xh Ym" or "Xm"
    public var formattedDuration: String {
        let hours = durationSeconds / 3600
        let minutes = (durationSeconds % 3600) / 60

        if hours > 0 {
            return "\(hours)h \(minutes)m"
        } else {
            return "\(minutes)m"
        }
    }

    /// Display title (fallback to date if no title)
    public var displayTitle: String {
        if let title = title, !title.isEmpty {
            return title
        }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return "Recording - \(formatter.string(from: date))"
    }

    /// Build stats metadata from a finished transcription, summing word and
    /// speaker counts across the mic and system channels.
    public static func from(
        result: TranscriptionResult,
        captureId: UUID,
        transcriptPath: String?,
        title: String?,
        date: Date = Date()
    ) -> RecordingMetadata {
        RecordingMetadata(
            id: captureId.uuidString,
            date: date,
            durationSeconds: Int(result.duration),
            wordCount: result.micWordCount + result.systemWordCount,
            speakerCount: result.micSpeakerCount + result.systemSpeakerCount,
            processingTimeMs: Int(result.processingTime * 1000),
            transcriptPath: transcriptPath,
            title: title
        )
    }
}
