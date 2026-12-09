import Foundation
import TranscriptedCaptureKit

struct TranscriptedDataDirectories {
    let meetingDirs: [URL]
    let dictationDirs: [URL]
    /// Writing day files. Empty only for hand-built values (tests) that pass
    /// no writing directory; `resolve()` always yields one.
    let writingDirs: [URL]
    let indexDir: URL
    let resolutionSource: CaptureLibraryResolutionSource
    let legacyFallbackAppended: Bool

    var meetingsDir: URL {
        meetingDirs[0]
    }

    var dictationsDir: URL {
        dictationDirs[0]
    }

    var watchedDirectories: [URL] {
        var seen: Set<String> = []
        var directories: [URL] = []

        for url in meetingDirs + dictationDirs + writingDirs {
            let path = url.standardizedFileURL.path
            guard !seen.contains(path) else { continue }
            seen.insert(path)
            directories.append(url)
        }

        return directories
    }

    /// Directories the server creates when missing: meetings, dictations, and
    /// the index. The writing folder is left for the app to create (it owns
    /// the folder's 0700 mode), so a user who never turns Writing on never
    /// gets an empty `writing/` folder. A missing writing folder is still
    /// watched by the watcher's periodic rescan.
    var directoriesToCreate: [URL] {
        var seen: Set<String> = []
        var directories: [URL] = []

        for url in meetingDirs + dictationDirs + [indexDir] {
            let path = url.standardizedFileURL.path
            guard !seen.contains(path) else { continue }
            seen.insert(path)
            directories.append(url)
        }

        return directories
    }

    init(
        meetingsDir: URL,
        dictationsDir: URL,
        writingDir: URL? = nil,
        indexDir: URL,
        resolutionSource: CaptureLibraryResolutionSource = .defaultCaptures,
        legacyFallbackAppended: Bool = false
    ) {
        self.meetingDirs = [meetingsDir]
        self.dictationDirs = [dictationsDir]
        self.writingDirs = writingDir.map { [$0] } ?? []
        self.indexDir = indexDir
        self.resolutionSource = resolutionSource
        self.legacyFallbackAppended = legacyFallbackAppended
    }

    init(
        meetingDirs: [URL],
        dictationDirs: [URL],
        writingDirs: [URL] = [],
        indexDir: URL,
        resolutionSource: CaptureLibraryResolutionSource = .defaultCaptures,
        legacyFallbackAppended: Bool = false
    ) {
        self.meetingDirs = meetingDirs
        self.dictationDirs = dictationDirs
        self.writingDirs = writingDirs
        self.indexDir = indexDir
        self.resolutionSource = resolutionSource
        self.legacyFallbackAppended = legacyFallbackAppended
    }

    static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default,
        homeDirectory: URL? = nil
    ) -> TranscriptedDataDirectories {
        let resolved = CaptureLibraryResolver.resolve(
            environment: environment,
            fileManager: fileManager,
            homeDirectory: homeDirectory
        )
        let indexOverride = environment["TRANSCRIPTED_INDEX_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }

        if let sharedDataRoot = resolved.sharedDataRoot {
            return TranscriptedDataDirectories(
                meetingDirs: resolved.meetingDirs,
                dictationDirs: resolved.dictationDirs,
                writingDirs: resolved.writingDirs,
                indexDir: indexOverride ?? sharedDataRoot,
                resolutionSource: resolved.resolutionSource,
                legacyFallbackAppended: resolved.legacyFallbackAppended
            )
        }

        let home = homeDirectory ?? fileManager.homeDirectoryForCurrentUser
        let defaultIndex = home
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("Transcripted", isDirectory: true)
            .appendingPathComponent("cache", isDirectory: true)

        return TranscriptedDataDirectories(
            meetingDirs: resolved.meetingDirs,
            dictationDirs: resolved.dictationDirs,
            writingDirs: resolved.writingDirs,
            indexDir: indexOverride ?? defaultIndex,
            resolutionSource: resolved.resolutionSource,
            legacyFallbackAppended: resolved.legacyFallbackAppended
        )
    }
}

/// The capture folders a running server reads. Agent hosts keep their server
/// running for days, and the app can move or switch the capture library
/// meanwhile, so the folders are resolved again whenever a file that records
/// the app's choice (`CaptureLibraryResolver.appLibraryRecordFiles`) changes
/// on disk. Checking costs one `stat` per file. The index folder never
/// changes: the index outlives a library change and reconcile brings it in
/// line with the new folders.
final class MCPLiveDirectories: @unchecked Sendable {
    private struct Stamp: Equatable {
        let inode: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    private let lock = NSLock()
    private let recordFiles: [URL]
    private let resolveDirectories: () -> TranscriptedDataDirectories
    private var stamps: [Stamp?]
    private var directories: TranscriptedDataDirectories

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default,
        homeDirectory: URL? = nil
    ) {
        let resolve = {
            TranscriptedDataDirectories.resolve(
                environment: environment,
                fileManager: fileManager,
                homeDirectory: homeDirectory
            )
        }
        self.resolveDirectories = resolve
        self.recordFiles = CaptureLibraryResolver.appLibraryRecordFiles(
            homeDirectory: homeDirectory,
            fileManager: fileManager
        )
        // Stamp before resolving, so a change landing in between is seen by
        // the next refresh instead of being folded into this one.
        self.stamps = recordFiles.map(Self.stamp)
        self.directories = resolve()
    }

    var current: TranscriptedDataDirectories {
        lock.withLock { directories }
    }

    /// Resolves again when a library record file changed. Returns the new
    /// folders when the meeting, dictation or writing folders moved, else nil.
    func refresh() -> TranscriptedDataDirectories? {
        let latest = recordFiles.map(Self.stamp)
        return lock.withLock {
            guard latest != stamps else { return nil }
            stamps = latest
            let resolved = resolveDirectories()
            func paths(_ urls: [URL]) -> [String] { urls.map(\.standardizedFileURL.path) }
            guard paths(resolved.meetingDirs) != paths(directories.meetingDirs)
                || paths(resolved.dictationDirs) != paths(directories.dictationDirs)
                || paths(resolved.writingDirs) != paths(directories.writingDirs) else {
                return nil
            }
            directories = TranscriptedDataDirectories(
                meetingDirs: resolved.meetingDirs,
                dictationDirs: resolved.dictationDirs,
                writingDirs: resolved.writingDirs,
                indexDir: directories.indexDir,
                resolutionSource: resolved.resolutionSource,
                legacyFallbackAppended: resolved.legacyFallbackAppended
            )
            return directories
        }
    }

    private static func stamp(_ url: URL) -> Stamp? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return Stamp(
            inode: UInt64(info.st_ino),
            size: Int64(info.st_size),
            mtimeSec: Int(info.st_mtimespec.tv_sec),
            mtimeNsec: Int(info.st_mtimespec.tv_nsec)
        )
    }
}
