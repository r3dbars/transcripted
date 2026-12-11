import Foundation

public protocol StatsStore {
    func recordSession(_ metadata: RecordingMetadata)

    func getTotalRecordingsCount() -> Int

    func getRecordings(from startDate: Date, to endDate: Date) -> [RecordingMetadata]

    func recordingExists(transcriptPath: String) -> Bool
}
