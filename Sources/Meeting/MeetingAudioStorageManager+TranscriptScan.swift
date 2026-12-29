import AVFoundation
import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

extension MeetingAudioStorageManager {
    private static let frontmatterPreviewByteLimit = 64 * 1024

    /// Private WAVs are found through the meeting's `<stem>_audio` folder, and
    /// sync apps, library moves and Finder renames can drop that folder while
    /// it is still empty. Put it back from the transcript ID, so conversion,
    /// playback and retention reach the audio again. Reads transcripts only
    /// while something is pending.
    static func restoreMissingPendingArchives(
        in meetingsFolder: URL,
        pendingRoot: URL,
        fileManager: FileManager,
        stopOnCancellation: Bool = false
    ) {
        guard isSafeNonSymlinkDirectory(pendingRoot, fileManager: fileManager),
              isSafeNonSymlinkDirectory(meetingsFolder, fileManager: fileManager) else { return }
        let pendingIDs = Set(((try? fileManager.contentsOfDirectory(atPath: pendingRoot.path)) ?? [])
            .compactMap(UUID.init(uuidString:)))
        guard !pendingIDs.isEmpty,
              let files = try? fileManager.contentsOfDirectory(
                at: meetingsFolder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
              ) else { return }

        // Shortest name first, so a sync app's "(conflicted copy)" never
        // takes the audio from the original.
        let transcripts = files.filter { $0.pathExtension == "md" }.sorted {
            ($0.lastPathComponent.count, $0.lastPathComponent) < ($1.lastPathComponent.count, $1.lastPathComponent)
        }
        var anchored = Set<UUID>()
        var missing: [(id: UUID, transcript: URL)] = []
        for transcript in transcripts {
            if stopOnCancellation, Task.isCancelled { return }
            let directory = MeetingArtifactRenamer.audioDirectoryURL(for: transcript)
            guard let id = transcriptInfo(forAudioDirectory: directory, meetingsFolder: meetingsFolder,
                                          fileManager: fileManager)?.captureID,
                  pendingIDs.contains(id) else { continue }
            if isSafeNonSymlinkDirectory(directory, fileManager: fileManager) {
                anchored.insert(id)
            } else {
                missing.append((id, transcript))
            }
        }
        for (id, transcript) in missing where anchored.insert(id).inserted {
            restorePendingArchive(for: transcript, id: id, pendingRoot: pendingRoot, fileManager: fileManager)
        }
    }

    private static func restorePendingArchive(
        for transcript: URL,
        id: UUID,
        pendingRoot: URL,
        fileManager: FileManager
    ) {
        let directory = MeetingArtifactRenamer.audioDirectoryURL(for: transcript)
        let audioRoot = directory.deletingLastPathComponent()
        do {
            try MeetingTranscriptFileUpdateSerializer.sync(protecting: [transcript]) {
                // The scan ran without the lock. A rename or delete may have
                // finished since, so check the meeting again before writing.
                guard transcriptInfo(forAudioDirectory: directory,
                                     meetingsFolder: transcript.deletingLastPathComponent(),
                                     fileManager: fileManager)?.captureID == id,
                      MeetingStoragePaths.pendingAudioDirectory(for: transcript, root: pendingRoot) != nil else { return }
                // mkdir never follows or replaces what is already at the path.
                for folder in [audioRoot, directory] {
                    guard mkdir(folder.path, 0o700) == 0 || errno == EEXIST else {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    }
                    guard isSafeNonSymlinkDirectory(folder, fileManager: fileManager) else {
                        throw CocoaError(.fileWriteFileExists)
                    }
                }
            }
        } catch {
            reportMaintenanceFailure("pending_archive_restore", error)
        }
    }

    static func audioArchiveDirectoriesWithTranscripts(
        in meetingsFolder: URL,
        fileManager: FileManager,
        stopOnCancellation: Bool = false
    ) -> [(directory: URL, transcript: TranscriptInfo)] {
        guard !stopOnCancellation || !Task.isCancelled else { return [] }
        let audioRoot = meetingsFolder.appendingPathComponent("audio", isDirectory: true)
        guard isSafeNonSymlinkDirectory(audioRoot, fileManager: fileManager) else { return [] }
        guard let directories = try? fileManager.contentsOfDirectory(
            at: audioRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var entries: [(directory: URL, transcript: TranscriptInfo)] = []
        for directory in directories {
            if stopOnCancellation, Task.isCancelled { break }
            guard isAudioArchiveDirectory(directory, fileManager: fileManager),
                  let transcript = transcriptInfo(
                      forAudioDirectory: directory,
                      meetingsFolder: meetingsFolder,
                      fileManager: fileManager
                  ) else { continue }
            entries.append((directory, transcript))
        }
        return entries
    }

    private static func isAudioArchiveDirectory(_ url: URL, fileManager: FileManager) -> Bool {
        guard url.lastPathComponent.hasSuffix("_audio") else { return false }
        return isSafeNonSymlinkDirectory(url, fileManager: fileManager)
    }

    struct TranscriptInfo {
        let referenceDate: Date
        let captureID: UUID
        /// Starred meetings keep their audio past the retention window.
        let isStarred: Bool
    }

    static func transcriptInfo(
        forAudioDirectory audioDirectory: URL,
        meetingsFolder: URL,
        fileManager: FileManager
    ) -> TranscriptInfo? {
        let name = audioDirectory.lastPathComponent
        guard name.hasSuffix("_audio") else { return nil }
        let stem = String(name.dropLast("_audio".count))
        let transcriptURL = meetingsFolder.appendingPathComponent(stem).appendingPathExtension("md")
        guard fileManager.fileExists(atPath: transcriptURL.path),
              let raw = previewRegularFileString(at: transcriptURL),
              let values = transcriptedMeetingFrontmatterValues(raw),
              let captureID = TranscriptFrontmatter.captureID(in: values) else {
            return nil
        }

        return TranscriptInfo(
            referenceDate: transcriptReferenceDate(for: transcriptURL, values: values),
            captureID: captureID,
            isStarred: MeetingStarFrontmatter.isStarred(values: values)
        )
    }

    private static func previewRegularFileString(at url: URL) -> String? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }

        let readTarget = min(Int(st.st_size), frontmatterPreviewByteLimit)
        guard readTarget > 0 else { return "" }

        var bytes = [UInt8](repeating: 0, count: readTarget)
        let bytesRead = bytes.withUnsafeMutableBytes { rawBuffer -> Int in
            guard let base = rawBuffer.baseAddress else { return -1 }
            var total = 0
            while total < readTarget {
                let n = read(fd, base.advanced(by: total), readTarget - total)
                if n > 0 {
                    total += n
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    return -1
                }
            }
            return total
        }
        guard bytesRead >= 0 else { return nil }
        return String(decoding: bytes.prefix(bytesRead), as: UTF8.self)
    }

    /// The frontmatter of an app-owned meeting transcript, or nil for any
    /// other Markdown.
    private static func transcriptedMeetingFrontmatterValues(_ raw: String) -> [String: String]? {
        guard raw.contains("\n## Full Transcript") || raw.contains("\n## Transcript"),
              let values = TranscriptFrontmatter.values(in: raw),
              values["capture_type"]?.lowercased() == "meeting" else {
            return nil
        }

        guard isValidTranscriptIdentifier(values["transcript_id"])
            || isValidTranscriptIdentifier(values["capture_id"]) else {
            return nil
        }
        return values
    }

    private static func transcriptReferenceDate(for url: URL, values: [String: String]) -> Date {
        if let frontmatterDate = TranscriptFrontmatter.recordedAt(values: values) {
            return frontmatterDate
        }

        let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        return values?.creationDate ?? values?.contentModificationDate ?? Date()
    }

    private static func isValidTranscriptIdentifier(_ value: String?) -> Bool {
        guard let value else { return false }
        return UUID(uuidString: value) != nil
    }
}
