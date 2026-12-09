import Foundation

/// Which kept file and source a Meetings play request opens: recompressed
/// and moved files, the open-vs-conversion race, and the source a transcript
/// row or the user picked. Split from `MeetingAudioPlayback.swift`.
enum MeetingAudioPlaybackLoadingPolicy {
    /// Resolve stem-rematched audio files after WAV→M4A recompression or moves.
    static func playableURL(for url: URL) -> URL {
        OwnFileResolver.resolveExistingFile(candidateURLs: [url]) ?? url
    }

    /// Compression can publish the M4A and remove the WAV between resolution and open.
    static func openRetainedFile<T>(for url: URL, using open: (URL) throws -> T) -> T? {
        let playable = playableURL(for: url)
        guard !Task.isCancelled else { return nil }
        if let file = try? open(playable) { return file }
        guard !Task.isCancelled, playable.pathExtension.lowercased() == "wav" else { return nil }
        let promoted = playable.deletingPathExtension().appendingPathExtension("m4a")
        guard !FileManager.default.fileExists(atPath: playable.path),
              (try? promoted.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              !Task.isCancelled else { return nil }
        return try? open(promoted)
    }

    /// Choice ids are "<file stem>:<path>"; the stem names the source.
    static func sourceStem(ofChoiceID id: String) -> String { String(id.prefix { $0 != ":" }) }

    static func choice(in attachment: MeetingAudioAttachment, sourceStem: String) -> MeetingAudioPlaybackChoice? {
        attachment.playbackChoices.first { Self.sourceStem(ofChoiceID: $0.id) == sourceStem }
    }

    /// Source for a transcript-row click with no user pick.
    static func rowChoice(in attachment: MeetingAudioAttachment, rowSourceStem: String?) -> MeetingAudioPlaybackChoice? {
        let fallback = attachment.defaultPlaybackChoice
        guard let rowSourceStem, let fallback,
              !["playback", "recording"].contains(Self.sourceStem(ofChoiceID: fallback.id)) else {
            return fallback
        }
        return choice(in: attachment, sourceStem: rowSourceStem) ?? fallback
    }

    static func choices(for attachment: MeetingAudioAttachment, preferredChoice: MeetingAudioPlaybackChoice?) -> [MeetingAudioPlaybackChoice] {
        let choices = attachment.playbackChoices
        guard let preferredChoice, choices.contains(where: { $0.id == preferredChoice.id }) else {
            return choices.first.map { [$0] } ?? []
        }
        // Source-aware controls should not silently switch from System to Mic.
        return [preferredChoice]
    }
}
