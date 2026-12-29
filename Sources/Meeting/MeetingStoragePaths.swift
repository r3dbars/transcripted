// MeetingStoragePaths.swift
// Split meeting storage between relocatable user captures and app-owned state.

import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

enum MeetingStoragePaths {

    /// Root: <capture-library>/meetings/
    static var root: URL {
        FileManager.default.meetingSupportDir
    }

    /// Meeting captures live directly in the meetings folder.
    static var transcriptsFolder: URL {
        root
    }

    /// A pending review must not mistake an offline custom library for an
    /// intentional switch to the default. The storage owner snapshots the
    /// configured root once and may prepare only its missing meetings child.
    static var speakerReviewTranscriptsFolder: URL? {
        TranscriptedStoragePreferences.speakerReviewMeetingsDirectory()
    }

    /// Retained mic/system audio for saved meetings.
    static var audioArchiveFolder: URL {
        let url = root.appendingPathComponent("audio", isDirectory: true)
        FileManager.default.ensurePrivateDirectory(at: url, context: "meeting audio archive")
        return url
    }

    /// Where a failed meeting's finished audio goes. Nil when the chosen
    /// library is offline, unlike `audioArchiveFolder`, which falls back.
    static var failedAudioPromotionRoot: URL? {
        speakerReviewTranscriptsFolder?.appendingPathComponent("audio", isDirectory: true)
    }

    static var pendingAudioRoot: URL {
        FileManager.default.transcriptedAppSupportRootURL
            .appendingPathComponent("tmp/pending-meeting-audio", isDirectory: true)
    }

    // Inside the failed queue's allowed audioCaptures root. The queue owns
    // these files until its M4A URLs have been persisted.
    static var failedAudioRoot: URL {
        FileManager.default.transcriptedAppSupportRootURL
            .appendingPathComponent("tmp/recordings/failed", isDirectory: true)
    }

    static func pendingAudioDirectory(for transcript: URL, root: URL = pendingAudioRoot) -> URL? {
        var status = stat()
        guard lstat(root.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR,
              lstat(transcript.path, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              let values = try? TranscriptFrontmatter.readValues(from: transcript),
              values["capture_type"]?.lowercased() == "meeting",
              let id = TranscriptFrontmatter.captureID(in: values) else { return nil }
        let directory = root.appendingPathComponent(id.uuidString, isDirectory: true)
        guard lstat(directory.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else { return nil }
        return directory
    }

    /// A regular file whose contents can't be read right now: offline in a
    /// synced folder, or no permission. Its ID and star are unknown.
    static func isUnreadableFile(_ url: URL) -> Bool {
        var status = stat()
        guard lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { return false }
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return true }
        defer { close(descriptor) }
        // As far as any header is read: a synced file can have its first
        // block on this Mac and fail on the next.
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var total = 0
        while total < 1024 * 1024 {
            let count = read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { return true }
            if count == 0 { break }
            total += count
        }
        return false
    }

    /// Sync apps name a conflicted copy by adding to the original's name.
    /// Used only for a transcript whose ID can't be read, so one unreadable
    /// file holds up its own meeting and not the whole library.
    static func mayBeCopies(_ first: URL, _ second: URL) -> Bool {
        // Two copies of a removed original share only the part before the
        // app's addition: "Meeting (Mac conflicted copy)", "Meeting.sync-conflict-…".
        let names = [first, second].map { url in
            let name = url.deletingPathExtension().lastPathComponent.lowercased()
            let addition = [" (", ".sync-conflict"].compactMap { name.range(of: $0, options: .backwards)?.lowerBound }.min()
            return String(name[..<(addition ?? name.endIndex)])
        }
        return names[0].hasPrefix(names[1]) || names[1].hasPrefix(names[0])
    }

    /// `.<name>-<UUID>.wav` or `.m4a`: the app's own unfinished audio, and
    /// nobody else's hidden files.
    static func isTemporaryAudioFileName(_ url: URL) -> Bool {
        guard ["m4a", "wav"].contains(where: { url.pathExtension.localizedCaseInsensitiveCompare($0) == .orderedSame }) else {
            return false
        }
        let hiddenStem = url.deletingPathExtension().lastPathComponent
        guard hiddenStem.hasPrefix(".") else { return false }
        let stem = String(hiddenStem.dropFirst())
        guard stem.count > 37 else { return false }
        let separatorIndex = stem.index(stem.endIndex, offsetBy: -37)
        guard stem[separatorIndex] == "-" else { return false }
        let uuidString = String(stem.suffix(36))
        return UUID(uuidString: uuidString) != nil
    }

    static var stateFolder: URL {
        FileManager.default.transcriptedStateDir
    }

    static var speakersDatabase: URL {
        stateFolder.appendingPathComponent("speakers.sqlite", isDirectory: false)
    }

    static var statsDatabase: URL {
        stateFolder.appendingPathComponent("stats.sqlite", isDirectory: false)
    }

    static var failedTranscriptionsFile: URL {
        stateFolder.appendingPathComponent("failed_transcriptions.json", isDirectory: false)
    }

    static var importedTranscriptionQueueFolder: URL {
        let url = stateFolder.appendingPathComponent("imported_transcription_queue", isDirectory: true)
        FileManager.default.ensurePrivateDirectory(at: url, context: "imported transcription queue")
        return url
    }

    static var cacheFolder: URL {
        FileManager.default.transcriptedCacheDir
    }

    static var logsFolder: URL {
        FileManager.default.transcriptedLogsDir
    }

    /// Owner-only speaker review samples live under tmp/recordings. Temporary
    /// per-meeting clips are cleaned after review; one UUID-keyed sample can stay
    /// so Settings > People still has audio evidence when review is deferred.
    static var speakerClipsFolder: URL {
        let url = recordingsScratch.appendingPathComponent("speaker_clips", isDirectory: true)
        FileManager.default.ensurePrivateDirectory(at: url, context: "meeting speaker clips")
        return url
    }

    /// Temporary scratch directory for in-progress recordings. Cleaned on a best-effort basis.
    static var recordingsScratch: URL {
        FileManager.default.transcriptedRecordingsDir
    }
}
