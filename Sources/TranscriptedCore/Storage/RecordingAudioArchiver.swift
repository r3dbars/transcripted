import Foundation

struct RetainedRecordingAudio: Equatable, Sendable {
    let directory: URL
    let micURL: URL?
    let systemURL: URL?
}

enum RecordingAudioArchiver {
    static func archive(
        micURL: URL?,
        systemURL: URL?,
        transcriptURL: URL,
        archiveRoot: URL,
        pendingDirectory: URL? = nil,
        archiveRootIsPrivate: Bool = false,
        fileManager: FileManager = .default
    ) throws -> RetainedRecordingAudio {
        guard micURL != nil || systemURL != nil else {
            throw CocoaError(.fileNoSuchFile)
        }

        let directory = archiveRoot.appendingPathComponent(
            "\(transcriptURL.deletingPathExtension().lastPathComponent)_audio",
            isDirectory: true
        )
        let directoryAlreadyExisted = fileManager.fileExists(atPath: directory.path)
        // A library's own `audio` folder may be a link; private storage never is.
        if archiveRootIsPrivate { try createUnlinkedDirectory(at: archiveRoot, fileManager: fileManager) }
        try createPrivateDirectory(at: directory, fileManager: fileManager)

        // Keep the library folder as the rename/migration anchor. Pending
        // WAVs follow the transcript ID, independent of its current stem.
        func destination(_ source: URL, stem: String) throws -> URL {
            let ext = fileExtension(for: source)
            if let pendingDirectory, ext.lowercased() == "wav" {
                for folder in [pendingDirectory.deletingLastPathComponent(), pendingDirectory] {
                    try createUnlinkedDirectory(at: folder, fileManager: fileManager)
                }
                return pendingDirectory.appendingPathComponent(stem).appendingPathExtension("wav")
            }
            return directory.appendingPathComponent(stem).appendingPathExtension(ext)
        }

        var firstCopyError: Error?
        let archivedMicURL: URL?
        if let micURL {
            // The silent placeholder keeps its identity through the archive:
            // renamed to `microphone.*` it would read as a real recording and
            // keep a system-less row retryable forever.
            let micStem = FailedTranscription.isMicrophonePlaceholder(micURL) ? "microphone_placeholder" : "microphone"
            do {
                archivedMicURL = try copyAudioFile(
                    from: micURL,
                    to: destination(micURL, stem: micStem),
                    library: directory,
                    fileManager: fileManager
                )
            } catch {
                firstCopyError = error
                archivedMicURL = nil
            }
        } else {
            archivedMicURL = nil
        }

        let systemStem = micURL == nil ? "recording" : "system_audio"
        let archivedSystemURL: URL?
        if let systemURL {
            do {
                archivedSystemURL = try copyAudioFile(
                    from: systemURL,
                    to: destination(systemURL, stem: systemStem),
                    library: directory,
                    fileManager: fileManager
                )
            } catch {
                firstCopyError = firstCopyError ?? error
                archivedSystemURL = nil
            }
        } else {
            archivedSystemURL = nil
        }

        // A damaged local track must not prevent the valid remote track from
        // becoming durable (or vice versa). Report failure only when none of the
        // supplied sources could be retained; callers can compare supplied and
        // returned URLs to avoid deleting a source that was not copied.
        guard archivedMicURL != nil || archivedSystemURL != nil else {
            // Do not leave an empty archive folder after a total copy failure.
            // Never remove a pre-existing folder: it may contain audio retained
            // by an earlier run with the same transcript stem.
            if !directoryAlreadyExisted {
                try? fileManager.removeItem(at: directory)
            }
            throw firstCopyError ?? CocoaError(.fileNoSuchFile)
        }

        return RetainedRecordingAudio(
            directory: directory,
            micURL: archivedMicURL,
            systemURL: archivedSystemURL
        )
    }

    private static func copyAudioFile(
        from sourceURL: URL,
        to destinationURL: URL,
        library: URL,
        fileManager: FileManager
    ) throws -> URL {
        let finalURL = uniqueURL(for: destinationURL, library: library, fileManager: fileManager)
        // A quit during a cross-volume copy must not expose a partial track.
        // Named like the app's other temporary audio, whatever the source
        // format, so stale cleanup and retention both remove a leftover.
        let temporary = finalURL.deletingLastPathComponent()
            .appendingPathComponent(".\(finalURL.deletingPathExtension().lastPathComponent)-\(UUID().uuidString).wav")
        defer { try? fileManager.removeItem(at: temporary) }
        try fileManager.copyItem(at: sourceURL, to: temporary)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        try fileManager.moveItem(at: temporary, to: finalURL)
        return finalURL
    }

    /// Playback, conversion and retention refuse a linked private folder, so
    /// audio written through one would never be found again.
    private static func createUnlinkedDirectory(at url: URL, fileManager: FileManager) throws {
        let existing = try? fileManager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
        guard existing == nil || existing == .typeDirectory else { throw CocoaError(.fileWriteFileExists) }
        try createPrivateDirectory(at: url, fileManager: fileManager)
    }

    private static func createPrivateDirectory(at url: URL, fileManager: FileManager) throws {
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        fileManager.restrictDirectoryToOwnerOnly(atPath: url.path)
    }

    private static func fileExtension(for url: URL) -> String {
        let ext = url.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        return ext.isEmpty ? "wav" : ext
    }

    /// A private WAV converts to `<name>.m4a` in the library folder, so its
    /// name must be free there too: an older recording's WAV would convert to
    /// the same file, and one of the two would be lost.
    private static func uniqueURL(for url: URL, library: URL, fileManager: FileManager) -> URL {
        func isTaken(_ url: URL) -> Bool {
            fileManager.fileExists(atPath: url.path)
                || fileManager.fileExists(atPath: library.appendingPathComponent(url.lastPathComponent).path)
        }
        guard isTaken(url) else { return url }

        let directory = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var suffix = 2

        while true {
            let candidate = directory
                .appendingPathComponent("\(stem)-\(suffix)")
                .appendingPathExtension(ext)
            if !isTaken(candidate) {
                return candidate
            }
            suffix += 1
        }
    }
}
