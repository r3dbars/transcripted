import CryptoKit
import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

enum HomeMeetingDeletionError: LocalizedError {
    case transcriptUnavailable
    case retranscriptionInProgress
    case libraryUnreadable

    var errorDescription: String? {
        switch self {
        case .transcriptUnavailable:
            return "This meeting was moved or removed before it could be deleted. Refresh the meetings list and try again."
        case .retranscriptionInProgress:
            return "This meeting is being transcribed again. Try deleting it after transcription finishes."
        case .libraryUnreadable:
            return "Transcripted couldn't read your meetings folder just now, so nothing was deleted. Try again in a moment."
        }
    }
}

enum HomeMeetingDeletion {
    struct Plan: Equatable, Sendable {
        let transcriptURLs: [URL]
        let summaryURLs: [URL]
        let audioDirectoryURLs: [URL]
        let audioAttachmentIDs: [String]
        /// `.meta/<capture_id>.json` pipeline metadata (format_version 2),
        /// trashed and restored with its transcript.
        var metadataSidecarURLs: [URL] = []

        /// Everything the deletion moves to the Trash.
        var trashedURLs: [URL] {
            transcriptURLs + summaryURLs + metadataSidecarURLs + audioDirectoryURLs
        }
    }

    struct UndoPayload: Sendable {
        let plan: Plan
        let trashedFiles: [TrashedFile]
    }

    /// Planning and moving must be one transaction with restyling, speaker
    /// rewrites, and saves. Otherwise a writer can read a meeting before Trash
    /// and recreate it afterward. Run this off the main actor: planning can
    /// hash large retained recordings and may wait for another file update.
    static func trash(
        _ item: RecentMeetingItem,
        fileManager: FileManager = .default
    ) throws -> UndoPayload {
        try withCurrentPlan(for: item, fileManager: fileManager) { plan in
            let urls = plan.trashedURLs
            let trashed = try CaptureTrashOperation.trash(urls, fileManager: fileManager)
            return UndoPayload(plan: plan, trashedFiles: trashed)
        }
    }

    /// Review actions bind to a saved recording identity, never a stale row or
    /// an arbitrary path. Resolve restyle renames while holding the writer lock.
    /// Unlike library duplicate cleanup, this action targets one recording only.
    static func trashReviewedRecording(
        transcriptURL: URL,
        transcriptID: UUID,
        meetingsRoot: URL,
        fileManager: FileManager = .default
    ) throws -> UndoPayload {
        do {
            return try MeetingTranscriptFileUpdateSerializer.sync {
                let root = canonicalPath(meetingsRoot)
                guard canonicalPath(transcriptURL.deletingLastPathComponent()) == root else {
                    throw HomeMeetingDeletionError.transcriptUnavailable
                }
                let candidates = [transcriptURL] + ((try? fileManager.contentsOfDirectory(
                    at: meetingsRoot, includingPropertiesForKeys: nil
                )) ?? [])
                guard let current = candidates.first(where: { url in
                    url.pathExtension == "md"
                        && canonicalPath(url.deletingLastPathComponent()) == root
                        && canonicalPath(url).hasPrefix(root + "/")
                        && isRegularFile(url, fileManager: fileManager)
                        && appOwnedMeetingTranscriptValues(url).flatMap(TranscriptFrontmatter.captureID(in:)) == transcriptID
                }) else { throw HomeMeetingDeletionError.transcriptUnavailable }
                let item = RecentMeetingItem(
                    title: "", date: Date(), startDate: nil, endDate: nil,
                    transcriptURL: current, audio: nil, speakerStatus: .ready
                )
                let plan = try plan(for: item, fileManager: fileManager, includeDuplicates: false)
                let urls = plan.trashedURLs
                let pending = MeetingStoragePaths.pendingAudioDirectory(for: current)
                guard urls.allSatisfy({ canonicalPath($0).hasPrefix(root + "/") || $0 == pending }) else {
                    throw HomeMeetingDeletionError.transcriptUnavailable
                }
                return try MeetingTranscriptFileUpdateSerializer.sync(protecting: plan.transcriptURLs) {
                    UndoPayload(plan: plan, trashedFiles: try CaptureTrashOperation.trash(urls, fileManager: fileManager))
                }
            }
        } catch MeetingTranscriptFileUpdateError.replacementInProgress {
            throw HomeMeetingDeletionError.retranscriptionInProgress
        }
    }

    static func restore(_ payload: UndoPayload, fileManager: FileManager = .default) {
        MeetingTranscriptFileUpdateSerializer.sync {
            // Preserve the existing non-overwriting Trash restore behavior.
            // Queued writers cannot interleave with the restore. This remains
            // best-effort if a Trash item is gone or a destination is occupied.
            CaptureTrashOperation.restore(payload.trashedFiles, fileManager: fileManager)
        }
    }

    private static func withCurrentPlan<T>(
        for item: RecentMeetingItem,
        fileManager: FileManager,
        _ operation: (Plan) throws -> T
    ) throws -> T {
        do {
            return try MeetingTranscriptFileUpdateSerializer.sync {
                // A preceding restyle may have renamed this row since its last
                // scan. Do not claim success or remove cached audio on a stale
                // target; let the caller refresh and act on the current row.
                guard isRegularFile(item.transcriptURL, fileManager: fileManager) else {
                    throw HomeMeetingDeletionError.transcriptUnavailable
                }
                let currentPlan = try plan(for: item, fileManager: fileManager)
                return try MeetingTranscriptFileUpdateSerializer.sync(protecting: currentPlan.transcriptURLs) {
                    try operation(currentPlan)
                }
            }
        } catch MeetingTranscriptFileUpdateError.replacementInProgress {
            throw HomeMeetingDeletionError.retranscriptionInProgress
        }
    }

    static func plan(
        for item: RecentMeetingItem,
        fileManager: FileManager = .default,
        includeDuplicates: Bool = true
    ) throws -> Plan {
        var transcriptURLs = OrderedURLSet()
        var summaryURLs = OrderedURLSet()
        var audioDirectoryURLs = OrderedURLSet()
        var audioAttachmentIDs: [String] = []

        transcriptURLs.insert(item.transcriptURL)
        insertOwnedSummary(for: item.transcriptURL, into: &summaryURLs, fileManager: fileManager)
        // Retained audio can be attached or recompressed after Home scanned the
        // row. Resolve it again while the deletion transaction owns the files.
        if let audio = MeetingAudioArchiveResolver.attachment(forTranscript: item.transcriptURL, fileManager: fileManager) {
            insertAudioDirectory(of: audio, into: &audioDirectoryURLs, fileManager: fileManager)
            audioAttachmentIDs.append(audio.id)
            if includeDuplicates && isAppOwnedMeetingTranscript(item.transcriptURL) {
                for duplicate in duplicateRetainedAudioMeetings(
                    matching: audio,
                    selectedTranscriptURL: item.transcriptURL,
                    fileManager: fileManager
                ) {
                    transcriptURLs.insert(duplicate.transcriptURL)
                    insertOwnedSummary(for: duplicate.transcriptURL, into: &summaryURLs, fileManager: fileManager)
                    insertAudioDirectory(of: duplicate.audio, into: &audioDirectoryURLs, fileManager: fileManager)
                    audioAttachmentIDs.append(duplicate.audio.id)
                }
            }
        }

        var metadataSidecarURLs = OrderedURLSet()
        for transcriptURL in transcriptURLs.urls {
            let values: [String: String]?
            do {
                values = try TranscriptFrontmatter.readValues(from: transcriptURL)
            } catch {
                // Without its ID, its private audio would stay behind for good.
                if privateAudioMayBeWaiting(fileManager: fileManager) { throw HomeMeetingDeletionError.libraryUnreadable }
                values = nil
            }
            // A sync app's conflicted copy shares the ID and the private audio.
            // Whichever one stays keeps it.
            if let values, let id = TranscriptFrontmatter.captureID(in: values),
               let pending = MeetingStoragePaths.pendingAudioDirectory(forMeeting: values),
               try !anotherTranscript(besides: transcriptURL, hasID: id, excluding: transcriptURLs.urls, fileManager: fileManager) {
                audioDirectoryURLs.insert(pending)
            }
            if let sidecarURL = ownedMetadataSidecarURL(for: transcriptURL, fileManager: fileManager) {
                metadataSidecarURLs.insert(sidecarURL)
            }
        }

        return Plan(
            transcriptURLs: transcriptURLs.urls,
            summaryURLs: summaryURLs.urls,
            audioDirectoryURLs: audioDirectoryURLs.urls,
            audioAttachmentIDs: audioAttachmentIDs,
            metadataSidecarURLs: metadataSidecarURLs.urls
        )
    }

    /// Private tracks play without a library folder, so the folder may be
    /// missing, or a symlink to something that isn't ours. Trash it only when
    /// it holds this meeting's audio, or is the empty folder conversion will
    /// publish into and no link led to it.
    private static func insertAudioDirectory(
        of audio: MeetingAudioAttachment,
        into audioDirectoryURLs: inout OrderedURLSet,
        fileManager: FileManager
    ) {
        let directory = canonicalPath(audio.directoryURL)
        let holdsAudio = (audio.urls + audio.retranscriptionURLs).contains {
            canonicalPath($0.deletingLastPathComponent()) == directory
        }
        // attributesOfItem describes a link itself, not what it points at.
        let isPlainFolder = [audio.directoryURL.deletingLastPathComponent(), audio.directoryURL].allSatisfy {
            (try? fileManager.attributesOfItem(atPath: $0.path))?[.type] as? FileAttributeType == .typeDirectory
        }
        // Finder's own file and an interrupted copy's hidden one don't count.
        let holdsOtherFiles = (try? fileManager.contentsOfDirectory(at: audio.directoryURL, includingPropertiesForKeys: nil))?
            .contains { $0.lastPathComponent != ".DS_Store" && !MeetingStoragePaths.isTemporaryAudioFileName($0) } ?? true
        guard holdsAudio || (isPlainFolder && !holdsOtherFiles) else { return }
        audioDirectoryURLs.insert(audio.directoryURL)
    }

    /// True as well when the folder is there but can't be listed.
    private static func privateAudioMayBeWaiting(fileManager: FileManager) -> Bool {
        let root = MeetingStoragePaths.pendingAudioRoot.path
        guard (try? fileManager.attributesOfItem(atPath: root)) != nil else { return false }
        return (try? fileManager.contentsOfDirectory(atPath: root))?.isEmpty != true
    }

    /// Throws when that can't be told, rather than trash a recording another
    /// transcript may still need.
    private static func anotherTranscript(
        besides transcriptURL: URL,
        hasID id: UUID,
        excluding deleted: [URL],
        fileManager: FileManager
    ) throws -> Bool {
        let deletedPaths = Set(deleted.map(canonicalPath))
        guard let siblings = try? fileManager.contentsOfDirectory(
            at: transcriptURL.deletingLastPathComponent(), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { throw HomeMeetingDeletionError.libraryUnreadable }
        for url in siblings where url.pathExtension == "md" && !deletedPaths.contains(canonicalPath(url)) {
            guard let type = (try? fileManager.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType else {
                // Renamed since the listing: it may be the one that needs the audio.
                throw HomeMeetingDeletionError.libraryUnreadable
            }
            guard type == .typeRegular else { continue }
            do {
                if let values = try TranscriptFrontmatter.readValues(from: url), values["capture_type"]?.lowercased() == "meeting",
                   TranscriptFrontmatter.captureID(in: values) == id { return true }
            } catch where MeetingStoragePaths.mayBeCopies(url, transcriptURL) {
                throw HomeMeetingDeletionError.libraryUnreadable
            } catch {
                continue // Unreadable, but another meeting's by its name.
            }
        }
        return false
    }

    /// The meeting's `.meta/<capture_id>.json`, when the transcript is an
    /// app-owned meeting, `.meta` is a real directory inside the meetings
    /// folder (never a symlink), and the sidecar is a regular file.
    private static func ownedMetadataSidecarURL(for transcriptURL: URL, fileManager: FileManager) -> URL? {
        guard let captureID = appOwnedMeetingTranscriptValues(transcriptURL).flatMap(TranscriptFrontmatter.captureID(in:)) else {
            return nil
        }
        let url = MeetingMetadataSidecar.url(forTranscript: transcriptURL, captureID: captureID)
        let metaDirectory = url.deletingLastPathComponent()
        let dirValues = try? metaDirectory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard dirValues?.isDirectory == true, dirValues?.isSymbolicLink != true else {
            return nil
        }
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values?.isRegularFile == true, values?.isSymbolicLink != true,
              fileManager.fileExists(atPath: url.path) else { return nil }
        let meetingsRoot = canonicalPath(transcriptURL.deletingLastPathComponent())
        let canonicalSidecar = canonicalPath(url)
        guard canonicalSidecar.hasPrefix(meetingsRoot + "/") else { return nil }
        return url
    }

    private static func duplicateRetainedAudioMeetings(
        matching selectedAudio: MeetingAudioAttachment,
        selectedTranscriptURL: URL,
        fileManager: FileManager
    ) -> [(transcriptURL: URL, audio: MeetingAudioAttachment)] {
        guard let selectedValues = appOwnedMeetingTranscriptValues(selectedTranscriptURL),
              let selectedTitle = normalizedTitle(selectedValues["title"]) else {
            return []
        }

        let meetingsDirectory = selectedTranscriptURL.deletingLastPathComponent()
        let keys: [URLResourceKey] = [.isRegularFileKey]
        guard let urls = try? fileManager.contentsOfDirectory(
            at: meetingsDirectory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let selectedPath = canonicalPath(selectedTranscriptURL)
        var candidates: [(URL, MeetingAudioAttachment)] = []
        for url in urls.sorted(by: { $0.path < $1.path }) {
            guard url.pathExtension == "md",
                  !url.deletingPathExtension().lastPathComponent.hasSuffix(".summary"),
                  canonicalPath(url) != selectedPath,
                  isRegularFile(url, fileManager: fileManager),
                  let values = appOwnedMeetingTranscriptValues(url),
                  normalizedTitle(values["title"]) == selectedTitle,
                  let audio = MeetingAudioArchiveResolver.attachment(forTranscript: url, fileManager: fileManager),
                  // The very same private files, not a second recording.
                  Set(audio.retranscriptionURLs.map(canonicalPath))
                    .isDisjoint(with: selectedAudio.retranscriptionURLs.map(canonicalPath)) else {
                continue
            }
            candidates.append((url, audio))
        }

        // Hashing reads every byte of retained audio, and this runs while the
        // transcript serializer is held (main-thread saves wait on it). A
        // recurring title can have many hour-long recordings, so only hash
        // candidates whose files are the same sizes in the same roles.
        guard !candidates.isEmpty,
              let selectedSizes = audioSizeSignature(for: selectedAudio, fileManager: fileManager) else {
            return []
        }
        let sizeMatches = candidates.filter { _, audio in
            audioSizeSignature(for: audio, fileManager: fileManager) == selectedSizes
        }
        guard !sizeMatches.isEmpty,
              let selectedSignature = audioSignature(for: selectedAudio) else {
            return []
        }

        return sizeMatches.filter { _, audio in
            audioSignature(for: audio) == selectedSignature
        }
    }

    /// Cheap pre-filter for `audioSignature`: equal digests imply equal sizes
    /// per role, so this never drops a real duplicate.
    private static func audioSizeSignature(
        for audio: MeetingAudioAttachment,
        fileManager: FileManager
    ) -> [String]? {
        var parts: [String] = []
        for url in audio.retranscriptionURLs {
            guard let size = (try? fileManager.attributesOfItem(atPath: url.path))?[.size] as? NSNumber else {
                return nil
            }
            parts.append("\(url.deletingPathExtension().lastPathComponent):\(size.uint64Value)")
        }
        return parts.isEmpty ? nil : parts.sorted()
    }

    /// Legacy artifact hygiene: users who ran the (now-removed) local AI
    /// summarizer have `<stem>.summary.md` sidecars on disk. Remove the
    /// sidecar alongside its transcript so it doesn't outlive the meeting
    /// it describes.
    private static func insertOwnedSummary(
        for transcriptURL: URL,
        into summaryURLs: inout OrderedURLSet,
        fileManager: FileManager
    ) {
        let summaryURL = legacySummarySidecarURL(for: transcriptURL)
        guard isOwnedSummary(summaryURL, for: transcriptURL, fileManager: fileManager) else {
            return
        }
        summaryURLs.insert(summaryURL)
    }

    /// `<stem>.summary.md` next to the transcript, matching the sidecar name
    /// the legacy local AI summarizer wrote.
    private static func legacySummarySidecarURL(for transcriptURL: URL) -> URL {
        let base = transcriptURL.deletingPathExtension()
        return base
            .deletingLastPathComponent()
            .appendingPathComponent("\(base.lastPathComponent).summary")
            .appendingPathExtension("md")
    }

    private static func isOwnedSummary(
        _ summaryURL: URL,
        for transcriptURL: URL,
        fileManager: FileManager
    ) -> Bool {
        guard fileManager.fileExists(atPath: summaryURL.path),
              let values = try? TranscriptFrontmatter.readValues(from: summaryURL),
              values["capture_type"] == "meeting_summary",
              values["source_transcript"] == transcriptURL.lastPathComponent else {
            return false
        }
        return true
    }

    private static func isAppOwnedMeetingTranscript(_ url: URL) -> Bool {
        appOwnedMeetingTranscriptValues(url) != nil
    }

    static func appOwnedMeetingTranscriptValues(_ url: URL) -> [String: String]? {
        guard let values = try? TranscriptFrontmatter.readValues(from: url),
              values["capture_type"]?.lowercased() == "meeting" else {
            return nil
        }
        guard isValidTranscriptIdentifier(values["transcript_id"])
            || isValidTranscriptIdentifier(values["capture_id"])
        else {
            return nil
        }
        return values
    }

    private static func normalizedTitle(_ value: String?) -> String? {
        guard let value else { return nil }
        let title = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? nil : title
    }

    private static func isValidTranscriptIdentifier(_ value: String?) -> Bool {
        guard let value else { return false }
        return UUID(uuidString: value) != nil
    }

    private static func audioSignature(for audio: MeetingAudioAttachment) -> AudioSignature? {
        let parts = audio.retranscriptionURLs.compactMap { url -> AudioSignature.Part? in
            guard let digest = audioFileDigest(url) else { return nil }
            return AudioSignature.Part(
                role: url.deletingPathExtension().lastPathComponent,
                digest: digest
            )
        }
        guard parts.count == audio.retranscriptionURLs.count,
              !parts.isEmpty else {
            return nil
        }
        return AudioSignature(parts: parts.sorted { lhs, rhs in
            lhs.role.localizedStandardCompare(rhs.role) == .orderedAscending
        })
    }

    private static func audioFileDigest(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }

        var hasher = SHA256()
        // Pool each chunk so the 1 MB reads don't pile up until the loop ends.
        // A read error still fails the digest (nil), never a partial hash.
        do {
            while try autoreleasepool(invoking: { () throws -> Bool in
                guard let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty else {
                    return false
                }
                hasher.update(data: data)
                return true
            }) {}
        } catch {
            return nil
        }

        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func isRegularFile(_ url: URL, fileManager: FileManager) -> Bool {
        // Home's directory scan prefetches URL resource values. Those values can
        // still say "regular file" after a restyle moves the transcript, so a
        // destructive action must query the current filesystem, not that cache.
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path) else { return false }
        return attributes[.type] as? FileAttributeType == .typeRegular
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }
}

private struct AudioSignature: Equatable {
    struct Part: Equatable {
        let role: String
        let digest: String
    }

    let parts: [Part]
}

private struct OrderedURLSet {
    private var seen: Set<String> = []
    private(set) var urls: [URL] = []

    mutating func insert(_ url: URL) {
        let key = url.standardizedFileURL.resolvingSymlinksInPath().path
        guard seen.insert(key).inserted else { return }
        urls.append(url)
    }
}
