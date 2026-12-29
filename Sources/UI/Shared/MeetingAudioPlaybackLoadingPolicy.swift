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
    /// A private WAV's M4A lands in `archive`, the meeting's library folder.
    static func openRetainedFile<T>(for url: URL, archive: URL? = nil, using open: (URL) throws -> T) -> T? {
        let playable = playableURL(for: url)
        guard !Task.isCancelled else { return nil }
        if let file = try? open(playable) { return file }
        guard !Task.isCancelled, playable.pathExtension.lowercased() == "wav" else { return nil }
        guard !FileManager.default.fileExists(atPath: playable.path) else { return nil }
        let name = playable.deletingPathExtension().appendingPathExtension("m4a").lastPathComponent
        for folder in [playable.deletingLastPathComponent(), archive].compactMap({ $0 }) {
            let promoted = folder.appendingPathComponent(name)
            guard !Task.isCancelled else { return nil }
            guard (try? promoted.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let file = try? open(promoted) else { continue }
            return file
        }
        return nil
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

extension MeetingAudioArchiveResolver {
    /// "Transcribe again" inputs from disk now, not from the last scan: the
    /// tracks move from private storage to the library while they convert.
    /// Nil when a side the row had is missing, so a meeting is never
    /// transcribed again from the other people's audio alone.
    static func currentRetranscriptionInput(
        forTranscript transcriptURL: URL,
        scanned: MeetingRetranscriptionInput,
        fileManager: FileManager = .default
    ) -> MeetingRetranscriptionInput? {
        let input = attachment(forTranscript: transcriptURL, fileManager: fileManager)?.retranscriptionInput ?? scanned
        // A track can still convert into the library after the lookup above.
        let archive = archiveDirectory(forTranscript: transcriptURL)
        func resolve(_ url: URL) -> URL? {
            OwnFileResolver.resolveExistingFile(candidateURLs: [url, archive.appendingPathComponent(url.lastPathComponent)])
        }
        guard let systemURL = resolve(input.systemURL) else { return nil }
        let micURL = input.micURL.flatMap(resolve)
        // The mix carries both sides on its own.
        let isMix = systemURL.deletingPathExtension().lastPathComponent == playbackStem
        guard micURL != nil || isMix || (input.micURL == nil && scanned.micURL == nil) else { return nil }
        // A private system track with no mic may be half of a meeting whose mic was
        // already converted into another copy's folder. A meeting that really
        // has no mic works again once this track reaches the library.
        func folder(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path }
        let isPrivate = folder(systemURL.deletingLastPathComponent().deletingLastPathComponent()) == folder(MeetingStoragePaths.pendingAudioRoot)
        let isSystemTrack = systemURL.deletingPathExtension().lastPathComponent == systemStem
        guard micURL != nil || !isPrivate || !isSystemTrack else { return nil }
        return MeetingRetranscriptionInput(micURL: micURL, systemURL: systemURL)
    }
}
