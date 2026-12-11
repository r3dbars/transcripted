import Foundation

/// Finds the file behind a capture URL that may have drifted since it was
/// scanned (a restyle rename, a WAV recompressed to M4A).
///
/// Reveal falls back to a same-stem sibling, then the first enclosing folder
/// that still exists. Open / read / play needs a regular file (direct hit or
/// same-stem sibling) or returns nil, so the caller shows an error.
enum OwnFileResolver {
    enum RevealOutcome: Equatable {
        /// Pass these URLs straight to `activateFileViewerSelecting(_:)`.
        case reveal([URL])
        /// Nothing on disk can be revealed; the caller should surface an error.
        case unavailable
    }

    // MARK: - Reveal-in-Finder

    static func resolveForReveal(
        candidateURLs: [URL]
    ) -> RevealOutcome {
        let fileManager = FileManager.default
        let candidates = sanitized(candidateURLs)
        guard !candidates.isEmpty else { return .unavailable }

        // 1. Direct hits — the recorded paths still exist.
        let existing = uniqued(candidates.filter { fileManager.fileExists(atPath: $0.path) })
        if !existing.isEmpty {
            return .reveal(existing)
        }

        // 2. Stem-tolerant rematch. Handles retained audio that was recompressed
        //    from `.wav` to `.m4a` after the row was scanned: same stem, new
        //    extension, same directory.
        let rematched = uniqued(candidates.compactMap { candidate in
            firstSibling(matchingStemOf: candidate, in: fileManager, requireRegularFile: false)
        })
        if !rematched.isEmpty {
            return .reveal(rematched)
        }

        // 3. Fall back to the first enclosing directory that still exists. For a
        //    renamed transcript this is the meetings folder; for audio it is the
        //    `<stem>_audio` bundle. Revealing the folder beats a dead click.
        for candidate in candidates {
            let directory = candidate.deletingLastPathComponent()
            if isDirectory(directory, fileManager: fileManager) {
                return .reveal([directory])
            }
        }

        return .unavailable
    }

    // MARK: - Open / read / play

    /// Resolves a single candidate set to an existing regular file, tolerant to a
    /// stem-only rename (WAV→M4A recompression). Returns `nil` when no regular
    /// file backs any candidate, so the caller can surface an error instead of
    /// opening/reading/playing a path that silently does nothing.
    static func resolveExistingFile(
        candidateURLs: [URL]
    ) -> URL? {
        let fileManager = FileManager.default
        let candidates = sanitized(candidateURLs)
        guard !candidates.isEmpty else { return nil }

        // 1. Direct hit — the recorded path is still a regular file.
        if let direct = candidates.first(where: { isRegularFile($0, fileManager: fileManager) }) {
            return direct
        }

        // 2. Stem-tolerant rematch to a sibling regular file.
        for candidate in candidates {
            if let sibling = firstSibling(matchingStemOf: candidate, in: fileManager, requireRegularFile: true) {
                return sibling
            }
        }

        return nil
    }

    // MARK: - Helpers

    private static func firstSibling(
        matchingStemOf candidate: URL,
        in fileManager: FileManager,
        requireRegularFile: Bool
    ) -> URL? {
        let directory = candidate.deletingLastPathComponent()
        let stem = candidate.deletingPathExtension().lastPathComponent
        guard !stem.isEmpty,
              let contents = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
              ) else {
            return nil
        }
        return contents
            .filter { $0.deletingPathExtension().lastPathComponent == stem }
            .filter { !requireRegularFile || isRegularFile($0, fileManager: fileManager) }
            .sorted { lhs, rhs in
                lhs.pathExtension.localizedCaseInsensitiveCompare(rhs.pathExtension) == .orderedAscending
            }
            .first
    }

    private static func isRegularFile(_ url: URL, fileManager: FileManager) -> Bool {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return false }
        return !isDirectory.boolValue
    }

    private static func isDirectory(_ url: URL, fileManager: FileManager) -> Bool {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return false }
        return isDirectory.boolValue
    }

    private static func sanitized(_ urls: [URL]) -> [URL] {
        urls.filter { !$0.path.isEmpty }
    }

    private static func uniqued(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        var result: [URL] = []
        for url in urls {
            let key = url.standardizedFileURL.resolvingSymlinksInPath().path
            if seen.insert(key).inserted {
                result.append(url)
            }
        }
        return result
    }
}
