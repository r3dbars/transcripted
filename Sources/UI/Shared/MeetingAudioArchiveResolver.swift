import Foundation

struct MeetingAudioPlaybackChoice: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let symbolName: String
    let urls: [URL]
}

struct MeetingAudioAttachment: Equatable, Sendable {
    let directoryURL: URL
    let urls: [URL]
    let retranscriptionURLs: [URL]

    /// The files' standardized paths, joined. Stored, not computed: every
    /// play button on the Meetings page compares it on each render.
    let id: String
    /// What playback treats as the same meeting across a rescan: its own
    /// archive folder, which WAV→M4A recompression and the post-save mix
    /// don't rename. A failed meeting's raw recordings share one temp folder
    /// with every other failed meeting's, so those match by their files.
    let meetingKey: String
    /// Derived once on init so rendering rows and menus never re-standardizes
    /// or re-sorts the file list.
    let playbackChoices: [MeetingAudioPlaybackChoice]
    let retranscriptionInput: MeetingRetranscriptionInput?

    init(directoryURL: URL, urls: [URL], retranscriptionURLs: [URL]? = nil, folderIsMeetingsOwn: Bool = true) {
        self.directoryURL = directoryURL
        self.urls = urls
        let resolvedRetranscriptionURLs = retranscriptionURLs ?? urls
        self.retranscriptionURLs = resolvedRetranscriptionURLs
        id = urls.map { $0.standardizedFileURL.path }.joined(separator: "|")
        let directoryKey = directoryURL.standardizedFileURL.path
        meetingKey = folderIsMeetingsOwn ? directoryKey : id
        playbackChoices = Self.preferredAudioFiles(in: urls).map(Self.playbackChoice(for:))
        retranscriptionInput = MeetingRetranscriptionInput.make(from: resolvedRetranscriptionURLs)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.meetingKey == rhs.meetingKey
            && lhs.id == rhs.id
            && lhs.directoryURL == rhs.directoryURL
            && lhs.urls == rhs.urls
            && lhs.retranscriptionURLs == rhs.retranscriptionURLs
    }

    static func retainedAudio(urls: [URL]) -> MeetingAudioAttachment? {
        guard let firstURL = urls.first else { return nil }
        return MeetingAudioAttachment(
            directoryURL: firstURL.deletingLastPathComponent(),
            urls: urls,
            folderIsMeetingsOwn: false
        )
    }

    var defaultPlaybackChoice: MeetingAudioPlaybackChoice? {
        playbackChoices.first
    }

    func playbackChoice(id: String?) -> MeetingAudioPlaybackChoice? {
        guard let id else { return defaultPlaybackChoice }
        return playbackChoices.first { $0.id == id } ?? defaultPlaybackChoice
    }

    private static func preferredAudioFiles(in urls: [URL]) -> [URL] {
        let preferredStems = ["playback", "recording", "system_audio", "microphone"]
        let preferredURLs = preferredStems.compactMap { firstAudioFile(named: $0, in: urls) }
        let preferredPaths = Set(preferredURLs.map { $0.standardizedFileURL.path })
        let remainingURLs = urls.filter { !preferredPaths.contains($0.standardizedFileURL.path) }
        return preferredURLs + remainingURLs
    }

    private static func playbackChoice(for url: URL) -> MeetingAudioPlaybackChoice {
        let stem = url.deletingPathExtension().lastPathComponent
        let metadata = playbackChoiceMetadata(for: stem)
        return MeetingAudioPlaybackChoice(
            id: "\(stem):\(url.standardizedFileURL.path)",
            title: metadata.title,
            symbolName: metadata.symbolName,
            urls: [url]
        )
    }

    private static func playbackChoiceMetadata(for stem: String) -> (title: String, symbolName: String) {
        switch stem {
        case "playback":
            return ("Mix", "waveform")
        case "recording":
            return ("Recording", "waveform")
        case "system_audio":
            return ("System", "speaker.wave.2.fill")
        case "microphone":
            return ("Mic", "mic.fill")
        default:
            return ("Audio", "waveform")
        }
    }

    private static func firstAudioFile(named stem: String, in urls: [URL]) -> URL? {
        urls
            .filter { $0.deletingPathExtension().lastPathComponent == stem }
            .sorted { lhs, rhs in
                lhs.pathExtension.localizedCaseInsensitiveCompare(rhs.pathExtension) == .orderedAscending
            }
            .first
    }
}

struct MeetingRetranscriptionInput: Equatable, Sendable {
    let micURL: URL?
    let systemURL: URL

    static func make(from urls: [URL]) -> MeetingRetranscriptionInput? {
        let filesByStem = urls.reduce(into: [String: URL]()) { result, url in
            let stem = url.deletingPathExtension().lastPathComponent
            result[stem] = result[stem] ?? url
        }

        if let playbackURL = filesByStem[MeetingAudioArchiveResolver.playbackStem] {
            return MeetingRetranscriptionInput(micURL: nil, systemURL: playbackURL)
        }

        if let importedURL = filesByStem[MeetingAudioArchiveResolver.importedStem] {
            return MeetingRetranscriptionInput(micURL: nil, systemURL: importedURL)
        }

        guard let systemURL = filesByStem[MeetingAudioArchiveResolver.systemStem] else {
            return nil
        }

        return MeetingRetranscriptionInput(
            micURL: filesByStem[MeetingAudioArchiveResolver.microphoneStem],
            systemURL: systemURL
        )
    }
}

enum MeetingAudioArchiveResolver {
    static let playbackStem = "playback"
    static let importedStem = "recording"
    static let systemStem = "system_audio"
    static let microphoneStem = "microphone"

    static func attachment(
        forTranscript transcriptURL: URL,
        recoveryStoreDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) -> MeetingAudioAttachment? {
        if let attachment = attachment(
            in: archiveDirectory(forTranscript: transcriptURL),
            fileManager: fileManager
        ) {
            return attachment
        }

        return recoveryAttachment(
            for: transcriptURL,
            recoveryStoreDirectory: recoveryStoreDirectory,
            fileManager: fileManager
        )
    }

    /// Resolve the displayed rows in order, checking the normally empty recovery
    /// journal once for the result set. The next search checks disk again.
    static func attachments(
        forTranscripts transcriptURLs: [URL],
        recoveryStoreDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) -> [MeetingAudioAttachment?] {
        var attachments = transcriptURLs.map { transcriptURL in
            attachment(in: archiveDirectory(forTranscript: transcriptURL), fileManager: fileManager)
        }
        guard let firstMissing = attachments.firstIndex(where: { $0 == nil }) else { return attachments }

        let journal = recoveryStoreDirectory ?? MeetingArtifactRecoveryStore.defaultDirectory
        guard fileManager.fileExists(atPath: journal.path) else { return attachments }
        let entries = try? fileManager.contentsOfDirectory(
            at: journal,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        guard entries?.isEmpty != true else { return attachments }

        // Let the store handle records and read failures, including capture-ID
        // matching, relocated libraries, and unreadable journal notifications.
        for index in firstMissing..<attachments.endIndex where attachments[index] == nil {
            attachments[index] = recoveryAttachment(
                for: transcriptURLs[index],
                recoveryStoreDirectory: journal,
                fileManager: fileManager
            )
        }
        return attachments
    }

    private static func recoveryAttachment(
        for transcriptURL: URL,
        recoveryStoreDirectory: URL?,
        fileManager: FileManager
    ) -> MeetingAudioAttachment? {
        let notice: MeetingArtifactRecoveryNotice?
        do {
            notice = try MeetingArtifactRecoveryStore.pendingNotice(
                for: transcriptURL,
                directory: recoveryStoreDirectory,
                fileManager: fileManager
            )
        } catch {
            MeetingArtifactRecoveryStore.notifyUnavailable(directory: recoveryStoreDirectory)
            return nil
        }
        guard let notice else { return nil }
        for candidateURL in [notice.sourceTranscriptURL, notice.targetTranscriptURL]
            where candidateURL.standardizedFileURL != transcriptURL.standardizedFileURL {
            if let attachment = attachment(
                in: archiveDirectory(forTranscript: candidateURL),
                fileManager: fileManager
            ) {
                return attachment
            }
        }
        return nil
    }

    private static func attachment(
        in directoryURL: URL,
        fileManager: FileManager
    ) -> MeetingAudioAttachment? {
        // Private tracks belong to the transcript ID, so they are found even
        // when a sync app or library move dropped the empty library folder.
        // List them first: conversion publishes the M4A before it removes the
        // WAV, so a track that moves meanwhile shows up twice, never not at all.
        let transcript = directoryURL.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(String(directoryURL.lastPathComponent.dropLast("_audio".count)))
            .appendingPathExtension("md")
        var privateTracks: [URL] = []
        if let pending = MeetingStoragePaths.pendingAudioDirectory(for: transcript),
           let tracks = try? fileManager.contentsOfDirectory(at: pending, includingPropertiesForKeys: nil) {
            privateTracks = tracks.filter { url in
                var status = stat()
                return url.pathExtension == "wav" && lstat(url.path, &status) == 0 && status.st_mode & S_IFMT == S_IFREG
            }
        }

        var regularFiles: [URL] = []
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: directoryURL.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue, let files = try? fileManager.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else {
                return nil
            }
            regularFiles = files.filter { url in
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
                return values?.isRegularFile == true
            }
        }
        regularFiles += privateTracks

        let systemURL = firstAudioFile(named: systemStem, in: regularFiles)
        let microphoneURL = firstAudioFile(named: microphoneStem, in: regularFiles)
        let liveURLs = [systemURL, microphoneURL].compactMap { $0 }
        let splitRetranscriptionURLs: [URL]?
        if let systemURL, let microphoneURL {
            splitRetranscriptionURLs = [systemURL, microphoneURL]
        } else {
            splitRetranscriptionURLs = nil
        }

        if let playbackURL = firstAudioFile(named: playbackStem, in: regularFiles) {
            return MeetingAudioAttachment(
                directoryURL: directoryURL,
                urls: [playbackURL],
                retranscriptionURLs: splitRetranscriptionURLs
            )
        }

        if let importedURL = firstAudioFile(named: importedStem, in: regularFiles) {
            return MeetingAudioAttachment(
                directoryURL: directoryURL,
                urls: [importedURL]
            )
        }

        guard !liveURLs.isEmpty else { return nil }
        return MeetingAudioAttachment(directoryURL: directoryURL, urls: liveURLs)
    }

    static func archiveDirectory(forTranscript transcriptURL: URL) -> URL {
        MeetingArtifactRenamer.audioDirectoryURL(for: transcriptURL)
    }

    private static func firstAudioFile(named stem: String, in urls: [URL]) -> URL? {
        urls
            .filter { $0.deletingPathExtension().lastPathComponent == stem }
            .sorted { lhs, rhs in
                lhs.pathExtension.localizedCaseInsensitiveCompare(rhs.pathExtension) == .orderedAscending
            }
            .first
    }
}
