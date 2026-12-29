import AVFoundation
import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

extension MeetingAudioStorageManager {
    private static let frontmatterPreviewByteLimit = 64 * 1024

    /// The one transcript a meeting's private WAVs belong to. A sync app can
    /// leave a second Markdown file with the same ID ("conflicted copy"); it
    /// must not take the audio, or decide on its own that the audio can go.
    struct PendingOwner {
        let transcript: URL
        let info: TranscriptInfo
    }

    /// Owners by transcript ID. Reads transcripts only while something is pending.
    static func pendingOwners(
        in meetingsFolder: URL,
        pendingRoot: URL,
        fileManager: FileManager,
        stopOnCancellation: Bool = false
    ) -> [UUID: PendingOwner] {
        guard isSafeNonSymlinkDirectory(pendingRoot, fileManager: fileManager),
              isSafeNonSymlinkDirectory(meetingsFolder, fileManager: fileManager) else { return [:] }
        let pendingIDs = Set(((try? fileManager.contentsOfDirectory(atPath: pendingRoot.path)) ?? [])
            .compactMap(UUID.init(uuidString:)))
        guard !pendingIDs.isEmpty,
              let list = transcriptsByCaptureID(in: meetingsFolder, fileManager: fileManager,
                                                stopOnCancellation: stopOnCancellation) else { return [:] }
        return list.byID.filter { pendingIDs.contains($0.key) }.compactMapValues { candidates in
            // Sync apps add to the name, so the original is the shortest one
            // that doesn't call itself a conflict.
            func rank(_ url: URL) -> (Int, Int, String) {
                let name = url.lastPathComponent
                return (name.localizedCaseInsensitiveContains("conflict") ? 1 : 0, name.count, name)
            }
            // An unreadable file may be the original, so nobody owns it yet.
            guard let owner = candidates.min(by: { rank($0.url) < rank($1.url) }),
                  !candidates.contains(where: { list.mayHaveUnreadableCopy(of: $0.url) }) else { return nil }
            return PendingOwner(transcript: owner.url, info: owner.info)
        }
    }

    /// Meetings in this folder that still have private audio, including any
    /// that can't convert yet because a copy of them can't be read.
    static func unfinishedMeetingCount(in meetingsFolder: URL, pendingRoot: URL, fileManager: FileManager) -> Int {
        guard isSafeNonSymlinkDirectory(pendingRoot, fileManager: fileManager) else { return 0 }
        let pendingIDs = Set(((try? fileManager.contentsOfDirectory(atPath: pendingRoot.path)) ?? [])
            .compactMap(UUID.init(uuidString:)))
        guard !pendingIDs.isEmpty else { return 0 }
        guard let list = transcriptsByCaptureID(in: meetingsFolder, fileManager: fileManager) else { return pendingIDs.count }
        return pendingIDs.filter { list.byID[$0] != nil }.count
    }

    struct TranscriptList {
        var byID: [UUID: [(url: URL, info: TranscriptInfo)]] = [:]
        var unreadable: [URL] = []

        func mayHaveUnreadableCopy(of transcript: URL) -> Bool {
            unreadable.contains { MeetingStoragePaths.mayBeCopies($0, transcript) }
        }
    }

    /// Every meeting transcript in the folder, by ID. More than one per ID
    /// means a sync app left a conflicted copy. Nil when the folder can't be
    /// read, a file moved meanwhile or the task was cancelled, never a partial list.
    static func transcriptsByCaptureID(
        in meetingsFolder: URL,
        fileManager: FileManager,
        stopOnCancellation: Bool = false
    ) -> TranscriptList? {
        guard let files = try? fileManager.contentsOfDirectory(
            at: meetingsFolder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return nil }
        var list = TranscriptList()
        for transcript in files where transcript.pathExtension == "md" {
            if stopOnCancellation, Task.isCancelled { return nil }
            let info: TranscriptInfo?
            do {
                info = try readTranscriptInfo(at: transcript)
            } catch {
                list.unreadable.append(transcript)
                continue
            }
            guard let info else {
                // lstat, so a broken link someone keeps here doesn't look moved.
                var status = stat()
                guard lstat(transcript.path, &status) == 0 else { return nil }
                continue
            }
            list.byID[info.captureID, default: []].append((url: transcript, info: info))
        }
        return list
    }

    /// Conversion publishes into the meeting's `<stem>_audio` folder. Sync
    /// apps, library moves and Finder renames can drop that folder while it is
    /// still empty, so put it back for the transcript that owns the audio.
    static func restorePendingArchive(for transcript: URL, pendingRoot: URL, fileManager: FileManager) {
        let directory = MeetingArtifactRenamer.audioDirectoryURL(for: transcript)
        do {
            try MeetingTranscriptFileUpdateSerializer.sync(protecting: [transcript]) {
                // Checked under the lock: a rename or delete may have finished
                // since the caller looked.
                guard isSafeNonSymlinkDirectory(transcript.deletingLastPathComponent(), fileManager: fileManager),
                      MeetingStoragePaths.pendingAudioDirectory(for: transcript, root: pendingRoot) != nil else { return }
                // mkdir never follows or replaces what is already at the path.
                for folder in [directory.deletingLastPathComponent(), directory] {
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
        guard fileManager.fileExists(atPath: transcriptURL.path) else { return nil }
        return try? readTranscriptInfo(at: transcriptURL)
    }

    /// Nil for anything that isn't an app-owned meeting. Throws when a regular
    /// file's contents can't be read, so its ID and star are unknown.
    private static func readTranscriptInfo(at transcriptURL: URL) throws -> TranscriptInfo? {
        guard let raw = try previewRegularFileString(at: transcriptURL),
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

    private static func previewRegularFileString(at url: URL) throws -> String? {
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT || errno == ELOOP { return nil }
            throw CocoaError(.fileReadUnknown)
        }
        defer { close(fd) }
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
        guard bytesRead >= 0 else { throw CocoaError(.fileReadUnknown) }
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
