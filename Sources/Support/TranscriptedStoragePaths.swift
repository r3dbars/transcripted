// TranscriptedStoragePaths.swift
// Shared storage layout helpers for Transcripted.

import Foundation

struct TranscriptedMCPDirectoriesManifest: Codable, Equatable {
    let version: Int
    let captureLibraryDirectory: String
    let meetingsDirectory: String
    let dictationsDirectory: String
    /// `<capture-library>/writing/`. Optional and additive within version 1:
    /// manifests written before Writing lack the key and still decode, and
    /// readers that predate it ignore it.
    let writingDirectory: String?
    let updatedAt: String
}

enum TranscriptedStoragePreferences {
    static let captureLibraryLocationKey = "transcriptSaveLocation"

    static func captureLibraryURL(
        userDefaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) -> URL {
        customCaptureLibraryURL(userDefaults: userDefaults, fileManager: fileManager)
            ?? fileManager.transcriptedDefaultCaptureLibraryDir
    }

    static func customCaptureLibraryURL(
        userDefaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) -> URL? {
        if let customPath = storedCustomCaptureLibraryPath(userDefaults: userDefaults) {
            guard customPath.hasPrefix("/") else {
                return nil
            }

            let candidate = URL(fileURLWithPath: customPath, isDirectory: true)
            // Security: reject tampered preferences that target traversal or system
            // roots while preserving the user's ability to choose their own library.
            if isSafeCaptureLibraryURL(candidate),
               isExistingCaptureLibraryURL(candidate, fileManager: fileManager) {
                return candidate.standardizedFileURL
            }
        }

        return nil
    }

    static func storedCustomCaptureLibraryPath(
        userDefaults: UserDefaults = .standard
    ) -> String? {
        guard let customPath = userDefaults.string(forKey: captureLibraryLocationKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !customPath.isEmpty else {
            return nil
        }
        return customPath
    }

    /// Raw configured capture-library paths from preferences, including paths
    /// that are currently unmounted or unavailable on disk, so legacy cleanup
    /// never deletes a directory that equals or contains the user's library.
    static func configuredCaptureLibraryPaths(
        userDefaults: UserDefaults = .standard
    ) -> [String] {
        guard let rawPath = storedCustomCaptureLibraryPath(userDefaults: userDefaults),
              rawPath.hasPrefix("/") else {
            return []
        }
        return [rawPath]
    }

    /// True when `targetURL` equals or is an ancestor of any configured capture
    /// library path (checked on both standardized raw paths and symlink-resolved
    /// existing prefixes so offline/unmounted destinations stay protected).
    static func targetOverlapsConfiguredCaptureLibrary(
        _ targetURL: URL,
        configuredPaths: [String],
        fileManager: FileManager = .default
    ) -> Bool {
        guard !configuredPaths.isEmpty else { return false }
        let rawTarget = trimmedStoragePath(targetURL.standardizedFileURL.path)
        let resolvedTarget = canonicalPathResolvingExistingAncestors(targetURL, fileManager: fileManager)

        for rawPath in configuredPaths {
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("/") else { continue }
            let libraryURL = URL(fileURLWithPath: trimmed, isDirectory: true)
            let rawLibrary = trimmedStoragePath(libraryURL.standardizedFileURL.path)
            let resolvedLibrary = canonicalPathResolvingExistingAncestors(libraryURL, fileManager: fileManager)

            if path(rawTarget, equalsOrIsAncestorOf: rawLibrary)
                || path(resolvedTarget, equalsOrIsAncestorOf: resolvedLibrary) {
                return true
            }
        }
        return false
    }

    private static func canonicalPathResolvingExistingAncestors(
        _ url: URL,
        fileManager: FileManager
    ) -> String {
        var current = url.standardizedFileURL
        var trailingComponents: [String] = []
        while current.path != "/", !fileManager.fileExists(atPath: current.path) {
            let last = current.lastPathComponent
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            trailingComponents.append(last)
            current = parent
        }
        var resolved = current.resolvingSymlinksInPath().standardizedFileURL
        for component in trailingComponents.reversed() {
            resolved = resolved.appendingPathComponent(component)
        }
        return trimmedStoragePath(resolved.path)
    }

    private static func path(_ ancestor: String, equalsOrIsAncestorOf descendant: String) -> Bool {
        let a = trimmedStoragePath(ancestor)
        let d = trimmedStoragePath(descendant)
        if a == d { return true }
        if a == "/" { return d.hasPrefix("/") }
        return d.hasPrefix(a + "/")
    }

    private static func trimmedStoragePath(_ path: String) -> String {
        guard path.count > 1 else { return path }
        var result = path
        while result.count > 1, result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    static func speakerReviewMeetingsDirectory(
        readConfiguredPath: () -> String? = { storedCustomCaptureLibraryPath() },
        defaultLibrary: () -> URL = { FileManager.default.transcriptedDefaultCaptureLibraryDir },
        fileManager: FileManager = .default
    ) -> URL? {
        // One authority snapshot: an unavailable configured root never grants
        // permission to read or mutate a different default library.
        let configuredPath = readConfiguredPath()
        let root: URL
        if let path = configuredPath {
            root = URL(fileURLWithPath: path, isDirectory: true)
            guard path.hasPrefix("/"), isSafeCaptureLibraryURL(root),
                  isExistingCaptureLibraryURL(root, fileManager: fileManager) else { return nil }
        } else {
            root = defaultLibrary()
        }
        let meetings = FileManager.meetingsDirectory(in: root)
        if !isExistingCaptureLibraryURL(meetings, fileManager: fileManager) {
            do {
                // The chosen root must still exist. Never recreate an offline
                // or removed custom root while preparing its legitimate child.
                try fileManager.createDirectory(at: meetings, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
            } catch { return nil }
        }
        guard isExistingCaptureLibraryURL(root, fileManager: fileManager),
              isExistingCaptureLibraryURL(meetings, fileManager: fileManager) else { return nil }
        return meetings
    }

    static func unavailableCustomCaptureLibraryPath(
        userDefaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) -> String? {
        guard let customPath = storedCustomCaptureLibraryPath(userDefaults: userDefaults),
              customCaptureLibraryURL(userDefaults: userDefaults, fileManager: fileManager) == nil else {
            return nil
        }
        return customPath
    }

    @discardableResult
    static func setCaptureLibraryURL(
        _ url: URL?,
        userDefaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) -> Bool {
        if let url {
            // Security: keep unsafe roots out of preferences while preserving custom
            // capture-library locations chosen in Settings.
            guard prepareCaptureLibraryURL(url, fileManager: fileManager) else {
                try? fileManager.writeTranscriptedMCPDirectoriesManifestIfNeeded(
                    captureLibraryURL: captureLibraryURL(userDefaults: userDefaults, fileManager: fileManager)
                )
                return false
            }
            let candidate = url.standardizedFileURL
            userDefaults.set(candidate.path, forKey: captureLibraryLocationKey)
        } else {
            userDefaults.removeObject(forKey: captureLibraryLocationKey)
        }

        try? fileManager.writeTranscriptedMCPDirectoriesManifestIfNeeded(
            captureLibraryURL: captureLibraryURL(userDefaults: userDefaults, fileManager: fileManager)
        )
        return true
    }

    static func isSafeCaptureLibraryURL(_ url: URL) -> Bool {
        // Delegates to the shared save-path safety predicate — see
        // CaptureLibraryPathSafety.swift's header comment for why this rule
        // lives in exactly one file, vendored into this target, TranscriptedCore
        // (RecordingValidator), and TranscriptedCaptureKit (CaptureLibraryResolver).
        CaptureLibraryPathSafety.isSafe(url)
    }

    static func isExistingCaptureLibraryURL(
        _ url: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        let candidate = url.standardizedFileURL
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: candidate.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    static func prepareCaptureLibraryURL(
        _ url: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        guard isSafeCaptureLibraryURL(url) else {
            return false
        }

        let root = url.standardizedFileURL
        let meetings = FileManager.meetingsDirectory(in: root)
        let dictations = FileManager.dictationsDirectory(in: root)
        let writing = FileManager.writingDirectory(in: root)
        let probe = root.appendingPathComponent(".transcripted-write-test-\(UUID().uuidString)", isDirectory: false)

        do {
            // A folder the user already has (shared, or their home) keeps its permissions;
            // the capture subfolders below are what stay owner-only.
            if !isExistingCaptureLibraryURL(root, fileManager: fileManager) {
                try fileManager.createPrivateDirectory(at: root)
            }
            try fileManager.createPrivateDirectory(at: meetings)
            try fileManager.createPrivateDirectory(at: dictations)
            try fileManager.createPrivateDirectory(at: writing)
            try Data().write(to: probe, options: [.atomic])
            fileManager.restrictFileToOwnerOnly(at: probe)
            try fileManager.removeItem(at: probe)
            return true
        } catch {
            try? fileManager.removeItem(at: probe)
            return false
        }
    }

    /// The folders `prepareCaptureLibraryURL` would create at `url` that don't
    /// exist yet: the root, then its meetings, dictations and writing folders.
    /// Settings records them before preparing a folder, so a cancelled switch
    /// can take back only what it made.
    static func captureLibraryFoldersMissing(
        at url: URL,
        fileManager: FileManager = .default
    ) -> [URL] {
        let root = url.standardizedFileURL
        let folders = [
            root,
            FileManager.meetingsDirectory(in: root),
            FileManager.dictationsDirectory(in: root),
            FileManager.writingDirectory(in: root),
        ]
        return folders.filter { !fileManager.fileExists(atPath: $0.path) }
    }

    /// Removes folders a cancelled library switch created, children before
    /// the root. Only `root` itself or its direct children are touched, and
    /// `rmdir` refuses any folder that isn't empty, so nothing that landed
    /// there since is ever deleted.
    static func removeEmptyCreatedCaptureLibraryFolders(_ folders: [URL], root: URL) {
        let root = root.standardizedFileURL
        let owned = folders
            .map(\.standardizedFileURL)
            .filter { $0.path == root.path || $0.deletingLastPathComponent().path == root.path }
        for folder in owned.sorted(by: { $0.path.count > $1.path.count }) {
            _ = folder.withUnsafeFileSystemRepresentation { path in
                path.map { Darwin.rmdir($0) }
            }
        }
    }
}

extension FileManager {
    private var userApplicationSupportDir: URL {
        urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
    }

    /// Test/CI override for the entire app-owned Transcripted container. When
    /// `TRANSCRIPTED_CONTAINER_DIR` holds an absolute path, every app-owned store
    /// (cache, state/speakers.sqlite/stats.sqlite, logs, tmp, and the default
    /// capture library) roots there instead of `~/Library/Application
    /// Support/Transcripted`. This is the single seam that keeps a test run from
    /// writing fixture data into the real user container — most notably the
    /// `RecentMeetingMetadataCache.shared` Home cache, whose `static let` captures
    /// its path at first access, so redirection has to happen at the container
    /// root, before any store is touched. Read fresh (never cached) so a harness
    /// that exports the variable before launch is always honored.
    private var transcriptedContainerOverrideURL: URL? {
        guard let raw = ProcessInfo.processInfo.environment["TRANSCRIPTED_CONTAINER_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              raw.hasPrefix("/") else {
            return nil
        }
        return URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
    }

    var transcriptedAppSupportRootURL: URL {
        if let override = transcriptedContainerOverrideURL {
            return override
        }
        return userApplicationSupportDir.appendingPathComponent("Transcripted", isDirectory: true)
    }

    var transcriptedMCPDirectoriesManifestURL: URL {
        transcriptedAppSupportRootURL.appendingPathComponent("mcp-directories.json", isDirectory: false)
    }

    var transcriptedLogsDirURL: URL {
        transcriptedAppSupportRootURL.appendingPathComponent("logs", isDirectory: true)
    }

    private func logDirectoryCreationFailure(context: String, url: URL, error: Error) {
        fputs("⚠️ STORAGE | failed to create \(context) at \(url.path): \(error.localizedDescription)\n", stderr)
    }

    private func ensuredPrivateDirectory(at url: URL, context: String) -> URL {
        ensurePrivateDirectory(at: url, context: context)
        return url
    }

    private func setPOSIXPermissionsIfNeeded(_ permissions: NSNumber, ofItemAtPath path: String) {
        // lstat checks existence and matches attributesOfItem (no symlink follow) in one syscall.
        var status = stat()
        guard lstat(path, &status) == 0 else { return }
        if Int(status.st_mode & 0o7777) == permissions.intValue { return }

        try? setAttributes([.posixPermissions: permissions], ofItemAtPath: path)
    }

    func ensurePrivateDirectory(at url: URL, context: String) {
        var status = stat()
        if lstat(url.path, &status) == 0,
           (status.st_mode & S_IFMT) == S_IFDIR,
           Int(status.st_mode & 0o7777) == 0o700 {
            return
        }
        do {
            try createPrivateDirectory(at: url)
        } catch {
            logDirectoryCreationFailure(context: context, url: url, error: error)
        }
    }

    /// App-owned Transcripted root.
    var transcriptedAppSupportDir: URL {
        ensuredPrivateDirectory(at: transcriptedAppSupportRootURL, context: "Transcripted app support root")
    }

    var transcriptedDefaultCaptureLibraryDir: URL {
        let url = transcriptedAppSupportDir.appendingPathComponent("captures", isDirectory: true)
        return ensuredPrivateDirectory(at: url, context: "Transcripted capture library parent")
    }

    var transcriptedCaptureLibraryDir: URL {
        // No chmod here: a custom root is only returned when it already exists, and it
        // keeps the user's permissions; the default root is made owner-only by its getter.
        let captureLibrary = TranscriptedStoragePreferences.captureLibraryURL(fileManager: self)
        try? writeTranscriptedMCPDirectoriesManifestIfNeeded(captureLibraryURL: captureLibrary)
        return captureLibrary
    }

    var transcriptedStateDir: URL {
        let url = transcriptedAppSupportDir.appendingPathComponent("state", isDirectory: true)
        return ensuredPrivateDirectory(at: url, context: "Transcripted state")
    }

    var transcriptedCacheDir: URL {
        let url = transcriptedAppSupportDir.appendingPathComponent("cache", isDirectory: true)
        return ensuredPrivateDirectory(at: url, context: "Transcripted cache")
    }

    var transcriptedWhisperModelsDir: URL {
        let url = transcriptedCacheDir.appendingPathComponent("whisperkit", isDirectory: true)
        return ensuredPrivateDirectory(at: url, context: "Transcripted Whisper models")
    }

    var transcriptedLogsDir: URL {
        ensuredPrivateDirectory(at: transcriptedLogsDirURL, context: "Transcripted logs")
    }

    var transcriptedTemporaryDir: URL {
        let url = transcriptedAppSupportDir.appendingPathComponent("tmp", isDirectory: true)
        return ensuredPrivateDirectory(at: url, context: "Transcripted tmp")
    }

    var transcriptedRecordingsDir: URL {
        let url = transcriptedTemporaryDir.appendingPathComponent("recordings", isDirectory: true)
        return ensuredPrivateDirectory(at: url, context: "Transcripted temporary recordings")
    }

    /// <capture-library>/meetings/
    var meetingSupportDir: URL {
        transcriptedCaptureLibrarySubdirectory(Self.meetingsDirectoryName)
    }

    /// <capture-library>/dictations/
    var dictationSupportDir: URL {
        transcriptedCaptureLibrarySubdirectory(Self.dictationsDirectoryName)
    }

    /// <capture-library>/writing/ (Writing day files, `Writing_<YYYY-MM-dd>.md`)
    var writingSupportDir: URL {
        transcriptedCaptureLibrarySubdirectory(Self.writingDirectoryName)
    }

    /// Sole source of truth for the `meetings` capture-library folder name.
    /// Both `meetingSupportDir` and `writeTranscriptedMCPDirectoriesManifestIfNeeded`
    /// read this constant so the two cannot drift apart.
    static let meetingsDirectoryName = "meetings"

    /// Sole source of truth for the `dictations` capture-library folder name.
    /// Both `dictationSupportDir` and `writeTranscriptedMCPDirectoriesManifestIfNeeded`
    /// read this constant so the two cannot drift apart.
    static let dictationsDirectoryName = "dictations"

    /// Sole source of truth for the `writing` capture-library folder name.
    /// Both `writingSupportDir` and `writeTranscriptedMCPDirectoriesManifestIfNeeded`
    /// read this constant so the two cannot drift apart.
    static let writingDirectoryName = "writing"

    /// `<library>/meetings/` for any capture library, without creating it.
    /// For code that works on a library other than the current one
    /// (relocation planning, preparing a new folder).
    static func meetingsDirectory(in captureLibrary: URL) -> URL {
        captureLibrary.appendingPathComponent(meetingsDirectoryName, isDirectory: true)
    }

    /// `<library>/dictations/` for any capture library, without creating it.
    static func dictationsDirectory(in captureLibrary: URL) -> URL {
        captureLibrary.appendingPathComponent(dictationsDirectoryName, isDirectory: true)
    }

    /// `<library>/writing/` for any capture library, without creating it.
    static func writingDirectory(in captureLibrary: URL) -> URL {
        captureLibrary.appendingPathComponent(writingDirectoryName, isDirectory: true)
    }

    private func transcriptedCaptureLibrarySubdirectory(_ name: String) -> URL {
        let url = transcriptedCaptureLibraryDir.appendingPathComponent(name, isDirectory: true)
        return ensuredPrivateDirectory(at: url, context: "Transcripted \(name) folder")
    }

    /// Create a directory and tighten it to owner-only access (0700).
    func createPrivateDirectory(at url: URL) throws {
        try createDirectory(at: url, withIntermediateDirectories: true)
        setPOSIXPermissionsIfNeeded(NSNumber(value: 0o700), ofItemAtPath: url.path)
    }

    /// Tighten a file to owner-only access (0600).
    func restrictFileToOwnerOnly(at url: URL) {
        setPOSIXPermissionsIfNeeded(NSNumber(value: 0o600), ofItemAtPath: url.path)
    }

    func restrictSQLiteArtifactsToOwnerOnly(at url: URL) {
        for artifact in [url, URL(fileURLWithPath: url.path + "-wal"), URL(fileURLWithPath: url.path + "-shm")] {
            restrictFileToOwnerOnly(at: artifact)
        }
    }

    func writeTranscriptedMCPDirectoriesManifestIfNeeded(
        captureLibraryURL: URL,
        manifestURL: URL? = nil,
        updatedAt: Date = Date()
    ) throws {
        let manifestURL = manifestURL ?? transcriptedMCPDirectoriesManifestURL
        let captureLibrary = captureLibraryURL.standardizedFileURL
        let manifestPath = manifestURL.standardizedFileURL.path

        // Fast path: if this process already verified or wrote the manifest for
        // this exact (manifestPath, captureLibrary.path), a single lstat confirms
        // the file still exists with 0600 permissions and unchanged mtime/size.
        var existingStat = stat()
        let manifestExists = lstat(manifestPath, &existingStat) == 0
        if manifestExists,
           TranscriptedMCPManifestCache.matches(
               manifestPath: manifestPath,
               captureLibraryPath: captureLibrary.path,
               stat: existingStat
           ) {
            return
        }

        // Reuses the same folder-name constants as `meetingSupportDir`/`dictationSupportDir`/
        // `writingSupportDir` (rather than calling those computed properties directly) so this
        // manifest write, which itself runs from inside `transcriptedCaptureLibraryDir`'s getter,
        // can't recurse back into `transcriptedCaptureLibraryDir` through them.
        let meetings = Self.meetingsDirectory(in: captureLibrary)
        let dictations = Self.dictationsDirectory(in: captureLibrary)
        let writing = Self.writingDirectory(in: captureLibrary)

        // A manifest written before Writing has no `writingDirectory`, so it
        // fails the last check and gets rewritten once with the key.
        if manifestExists,
           let existingData = try? Data(contentsOf: manifestURL),
           let existing = try? JSONDecoder().decode(TranscriptedMCPDirectoriesManifest.self, from: existingData),
           existing.captureLibraryDirectory == captureLibrary.path,
           existing.meetingsDirectory == meetings.path,
           existing.dictationsDirectory == dictations.path,
           existing.writingDirectory == writing.path {
            restrictFileToOwnerOnly(at: manifestURL)
            var verifiedStat = stat()
            if lstat(manifestPath, &verifiedStat) == 0 {
                TranscriptedMCPManifestCache.record(
                    manifestPath: manifestPath,
                    captureLibraryPath: captureLibrary.path,
                    stat: verifiedStat
                )
            }
            return
        }

        let manifest = TranscriptedMCPDirectoriesManifest(
            version: 1,
            captureLibraryDirectory: captureLibrary.path,
            meetingsDirectory: meetings.path,
            dictationsDirectory: dictations.path,
            writingDirectory: writing.path,
            updatedAt: ISO8601DateFormatter().string(from: updatedAt)
        )

        try createPrivateDirectory(at: manifestURL.deletingLastPathComponent())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(manifest).write(to: manifestURL, options: [.atomic])
        restrictFileToOwnerOnly(at: manifestURL)
        var writtenStat = stat()
        if lstat(manifestPath, &writtenStat) == 0 {
            TranscriptedMCPManifestCache.record(
                manifestPath: manifestPath,
                captureLibraryPath: captureLibrary.path,
                stat: writtenStat
            )
        }
    }
}

private final class TranscriptedMCPManifestCache: @unchecked Sendable {
    private struct Stamp: Equatable {
        let captureLibraryPath: String
        let mtimeSec: Int
        let mtimeNsec: Int
        let size: off_t
        let inode: UInt64
    }

    private static let shared = TranscriptedMCPManifestCache()
    private let lock = NSLock()
    private var entries: [String: Stamp] = [:]

    static func matches(manifestPath: String, captureLibraryPath: String, stat st: stat) -> Bool {
        guard (st.st_mode & S_IFMT) == S_IFREG,
              Int(st.st_mode & 0o7777) == 0o600 else { return false }
        let candidate = Stamp(
            captureLibraryPath: captureLibraryPath,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            size: st.st_size,
            inode: st.st_ino
        )
        shared.lock.lock()
        defer { shared.lock.unlock() }
        return shared.entries[manifestPath] == candidate
    }

    static func record(manifestPath: String, captureLibraryPath: String, stat st: stat) {
        guard (st.st_mode & S_IFMT) == S_IFREG,
              Int(st.st_mode & 0o7777) == 0o600 else { return }
        let stamp = Stamp(
            captureLibraryPath: captureLibraryPath,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            size: st.st_size,
            inode: st.st_ino
        )
        shared.lock.lock()
        if shared.entries.count >= 64 {
            shared.entries.removeAll(keepingCapacity: true)
        }
        shared.entries[manifestPath] = stamp
        shared.lock.unlock()
    }
}

/// One-time launch cleanup for the retired experimental ChatGPT companion's
/// `Application Support/Transcripted/companion/` directory (which stored
/// `connection.json` with a bearer token and a Unix socket). Strictly bounded
/// to the direct `companion` child of the Transcripted app-support root and
/// refuses any symlinked root, symlinked target, or out-of-root path.
enum LegacyCompanionDirectoryCleanup {
    static let directoryName = "companion"
    static let completedDefaultsKey = "legacyCompanionDirectoryCleanedUp"

    enum Outcome: Equatable {
        case alreadyCompleted
        case absent
        case removed
        case refused(String)
        case failed
    }

    @discardableResult
    static func runOnceIfNeeded(
        appSupportRoot: URL = FileManager.default.transcriptedAppSupportRootURL,
        userDefaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) -> Outcome {
        if userDefaults.bool(forKey: completedDefaultsKey) {
            return .alreadyCompleted
        }

        let targetURL = appSupportRoot.appendingPathComponent(directoryName, isDirectory: true)
        let outcome = removeLegacyDirectory(
            targetURL: targetURL,
            inside: appSupportRoot,
            userDefaults: userDefaults,
            fileManager: fileManager
        )
        switch outcome {
        case .removed, .absent:
            userDefaults.set(true, forKey: completedDefaultsKey)
        case .alreadyCompleted, .refused, .failed:
            break
        }
        return outcome
    }

    static func removeLegacyDirectory(
        targetURL: URL,
        inside appSupportRoot: URL,
        userDefaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) -> Outcome {
        guard appSupportRoot.isFileURL,
              targetURL.isFileURL,
              appSupportRoot.path.hasPrefix("/"),
              targetURL.path.hasPrefix("/") else {
            return .refused("non_absolute_path")
        }

        guard !targetURL.pathComponents.contains(".."),
              !appSupportRoot.pathComponents.contains("..") else {
            return .refused("path_traversal")
        }

        let rootPath = trimmedPath(appSupportRoot.standardizedFileURL.path)
        guard !rootPath.isEmpty, rootPath != "/" else {
            return .refused("invalid_root")
        }

        var rootStat = stat()
        if lstat(rootPath, &rootStat) != 0 {
            return errno == ENOENT ? .absent : .refused("unreadable_root")
        }
        if (rootStat.st_mode & S_IFMT) == S_IFLNK {
            return .refused("symlinked_root")
        }
        guard (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            return .refused("non_directory_root")
        }

        let canonicalRoot = trimmedPath(appSupportRoot.standardizedFileURL.resolvingSymlinksInPath().path)
        guard !canonicalRoot.isEmpty, canonicalRoot != "/" else {
            return .refused("invalid_canonical_root")
        }

        let standardizedTarget = targetURL.standardizedFileURL
        guard standardizedTarget.lastPathComponent == directoryName else {
            return .refused("unexpected_directory_name")
        }

        let targetParent = trimmedPath(standardizedTarget.deletingLastPathComponent().resolvingSymlinksInPath().path)
        guard targetParent == canonicalRoot else {
            return .refused("outside_app_support_root")
        }

        let configuredLibraryPaths = TranscriptedStoragePreferences.configuredCaptureLibraryPaths(
            userDefaults: userDefaults
        )
        if TranscriptedStoragePreferences.targetOverlapsConfiguredCaptureLibrary(
            standardizedTarget,
            configuredPaths: configuredLibraryPaths,
            fileManager: fileManager
        ) {
            return .refused("overlaps_capture_library")
        }

        let rawTargetPath = trimmedPath(standardizedTarget.path)
        var targetStat = stat()
        if lstat(rawTargetPath, &targetStat) != 0 {
            return errno == ENOENT ? .absent : .failed
        }
        if (targetStat.st_mode & S_IFMT) == S_IFLNK {
            return .refused("symlinked_target")
        }
        guard (targetStat.st_mode & S_IFMT) == S_IFDIR else {
            return .refused("non_directory_target")
        }

        let canonicalTarget = trimmedPath(standardizedTarget.resolvingSymlinksInPath().path)
        let expectedCanonicalTarget = canonicalRoot + "/" + directoryName
        guard canonicalTarget == expectedCanonicalTarget,
              canonicalTarget.hasPrefix(canonicalRoot + "/") else {
            return .refused("canonical_path_mismatch")
        }

        if TranscriptedStoragePreferences.targetOverlapsConfiguredCaptureLibrary(
            URL(fileURLWithPath: canonicalTarget, isDirectory: true),
            configuredPaths: configuredLibraryPaths,
            fileManager: fileManager
        ) {
            return .refused("overlaps_capture_library")
        }

        do {
            try fileManager.removeItem(atPath: canonicalTarget)
            return .removed
        } catch {
            return .failed
        }
    }

    private static func trimmedPath(_ path: String) -> String {
        guard path.count > 1 else { return path }
        var result = path
        while result.count > 1, result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }
}
