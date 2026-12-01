import Foundation
import TranscriptedCore

enum SpeakerNamingMetadata {
    /// Reads the meeting's name off the main thread. The background restyle
    /// renames the file, so a missing file is found again by its
    /// transcript id.
    static func meetingTitle(for request: SpeakerNamingRequest) async -> String? {
        let url = request.transcriptURL
        let transcriptID = request.transcriptId
        return await Task.detached(priority: .utility) { () -> String? in
            var transcriptURL: URL? = url
            if !FileManager.default.fileExists(atPath: url.path) {
                transcriptURL = TranscriptSaver.existingTranscriptURL(
                    in: url.deletingLastPathComponent(),
                    transcriptId: transcriptID
                )
            }
            return transcriptURL.flatMap { MeetingTranscriptStyler.displayTranscriptPreview(at: $0)?.title }
        }.value
    }

    /// Who was invited to the calendar event this meeting started with.
    /// Imported recordings are skipped: their saved time is when the file
    /// was made, not a calendar slot.
    static func invitees(for request: SpeakerNamingRequest) async -> (names: [String], remoteVoices: Int?, invitedPeople: Int)? {
        let url = request.transcriptURL
        let transcriptID = request.transcriptId
        let recording = await Task.detached(priority: .utility) { () -> (start: Date, remoteVoices: Int?)? in
            var transcriptURL: URL? = url
            if !FileManager.default.fileExists(atPath: url.path) {
                transcriptURL = TranscriptSaver.existingTranscriptURL(
                    in: url.deletingLastPathComponent(),
                    transcriptId: transcriptID
                )
            }
            guard let transcriptURL,
                let values = try? TranscriptFrontmatter.readValues(from: transcriptURL),
                values["imported_at"] == nil,
                let start = TranscriptFrontmatter.recordedAt(values: values)
            else { return nil }
            // Format 2 omits a zero count; earlier files always wrote it.
            let remoteVoices = values["system_speakers"].flatMap { Int($0) }
                ?? (values["format_version"] == "2" ? 0 : nil)
            return (start, remoteVoices)
        }.value
        guard let recording else { return nil }
        // Names for the chips, and the same people count the diarizer's cap
        // uses (email-only invitees count), from one calendar read.
        guard let invite = await MeetingInviteeCalendarReader.shared.invitees(recordingStart: recording.start),
              invite.invitedPeople > 0 else { return nil }
        return (invite.names, recording.remoteVoices, invite.invitedPeople)
    }

}
