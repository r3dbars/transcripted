import Foundation

/// Keeps the bundled `llama-server` copied to `mcp/llama-server`, where the
/// MCP helper runs it, on the helper's refresh rule: copy it when it's
/// missing or its bytes differ from the app's, so an app update replaces
/// it. The helper also insists the copy is a regular file (not a link),
/// owned by this user and not group- or world-writable, so a copy with the
/// right bytes but the wrong type, owner or mode is replaced too. The copy
/// keeps the file's bytes, so its code signature stays intact. Every path
/// that installs or refreshes the helper calls this, and so does the
/// agent-use check when only the helper's `wanted` marker says an agent is
/// in use. It never fails the helper install: without the program, agents
/// still search by words.
enum AgentSearchProgramSync {
    static let programName = (AgentSearchPaths.programPath as NSString).lastPathComponent

    enum Outcome: Equatable {
        /// The feature is switched off in this build; nothing copied.
        case featureOff
        /// This app build has no program next to its helper.
        case bundledProgramMissing
        /// The installed copy already matches and the helper can run it.
        case unchanged
        /// Copied fresh or replaced a stale or unusable copy.
        case installed
        /// The copy failed; whatever was installed before stays.
        case failed
    }

    /// The program sits beside the bundled helper in `Contents/Helpers`.
    static func bundledProgramURL(besideBundledHelper bundledHelperURL: URL) -> URL {
        bundledHelperURL.deletingLastPathComponent()
            .appendingPathComponent(programName, isDirectory: false)
    }

    /// The installed copy sits beside the installed helper in `mcp/`.
    static func installedProgramURL(besideInstalledHelper installedHelperURL: URL) -> URL {
        installedHelperURL.deletingLastPathComponent()
            .appendingPathComponent(programName, isDirectory: false)
    }

    @discardableResult
    static func sync(
        bundledHelperURL: URL?,
        installedHelperURL: URL,
        featureAvailable: Bool = AgentSearchFeature.bundledServerCanLoadSearchModel,
        fileManager: FileManager = .default
    ) -> Outcome {
        sync(
            bundledHelperURL: bundledHelperURL,
            programURL: installedProgramURL(besideInstalledHelper: installedHelperURL),
            featureAvailable: featureAvailable,
            fileManager: fileManager
        )
    }

    /// Copies the program beside `bundledHelperURL` to `programURL`.
    @discardableResult
    static func sync(
        bundledHelperURL: URL?,
        programURL destination: URL,
        featureAvailable: Bool = AgentSearchFeature.bundledServerCanLoadSearchModel,
        fileManager: FileManager = .default
    ) -> Outcome {
        guard featureAvailable else { return .featureOff }
        guard let bundledHelperURL else { return .bundledProgramMissing }
        let source = bundledProgramURL(besideBundledHelper: bundledHelperURL)
        guard fileManager.isExecutableFile(atPath: source.path) else { return .bundledProgramMissing }
        guard source.standardizedFileURL.path != destination.standardizedFileURL.path else { return .unchanged }
        if helperCanRun(destination),
           Self.fileMatchesExactly(source: source, destination: destination, fileManager: fileManager) {
            return .unchanged
        }

        let directory = destination.deletingLastPathComponent()
        let staged = directory.appendingPathComponent(".\(programName).install-\(UUID().uuidString)", isDirectory: false)
        defer {
            if fileManager.fileExists(atPath: staged.path) {
                try? fileManager.removeItem(at: staged)
            }
        }
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try fileManager.copyItem(at: source, to: staged)
            try fileManager.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: staged.path)
        } catch {
            return .failed
        }
        // One rename over whatever is there (an old copy or a link; a link's
        // target is never touched), so a server already running from the
        // old copy keeps its file until it exits.
        guard rename(staged.path, destination.path) == 0, helperCanRun(destination) else { return .failed }
        return .installed
    }

    /// Avoids reading tens of megabytes of `llama-server` on every launch when
    /// exact size + nanosecond mtime already match the bundled copy (`copyItem`
    /// preserves `st_mtimespec`). Falls back to `contentsEqual` on mismatch.
    static func fileMatchesExactly(source: URL, destination: URL, fileManager: FileManager) -> Bool {
        var src = stat()
        var dst = stat()
        if lstat(source.path, &src) == 0,
           lstat(destination.path, &dst) == 0,
           (src.st_mode & S_IFMT) == S_IFREG,
           (dst.st_mode & S_IFMT) == S_IFREG,
           src.st_size == dst.st_size,
           src.st_mtimespec.tv_sec == dst.st_mtimespec.tv_sec,
           src.st_mtimespec.tv_nsec == dst.st_mtimespec.tv_nsec {
            return true
        }
        return fileManager.contentsEqual(atPath: source.path, andPath: destination.path)
    }

    /// The helper's own rule for the program file (`programFileIsPrivate`
    /// in `Tools/TranscriptedMCP`): a regular file, not a link, owned by
    /// this user, not writable by group or others, and executable.
    static func helperCanRun(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
            && info.st_mode & S_IFMT == S_IFREG
            && info.st_uid == getuid()
            && info.st_mode & 0o022 == 0
            && access(url.path, X_OK) == 0
    }
}
