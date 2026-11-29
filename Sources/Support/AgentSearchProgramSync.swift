import Foundation

/// Keeps the bundled `llama-server` copied next to the installed MCP helper
/// (`mcp/llama-server`), on the helper's refresh rule: copy it when it's
/// missing or its bytes differ from the app's, so an app update replaces
/// it. The copy keeps the file's bytes, so its code signature stays intact.
/// Every path that installs or refreshes the helper calls this. It never
/// fails the helper install: without the program, agents still search by
/// words.
enum AgentSearchProgramSync {
    static let programName = "llama-server"

    enum Outcome: Equatable {
        /// The feature is switched off in this build; nothing copied.
        case featureOff
        /// This app build has no program next to its helper.
        case bundledProgramMissing
        /// The installed copy already matches.
        case unchanged
        /// Copied fresh or replaced a stale copy.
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
        guard featureAvailable else { return .featureOff }
        guard let bundledHelperURL else { return .bundledProgramMissing }
        let source = bundledProgramURL(besideBundledHelper: bundledHelperURL)
        let destination = installedProgramURL(besideInstalledHelper: installedHelperURL)
        guard fileManager.isExecutableFile(atPath: source.path) else { return .bundledProgramMissing }
        guard source.standardizedFileURL.path != destination.standardizedFileURL.path else { return .unchanged }
        if fileManager.isExecutableFile(atPath: destination.path),
           fileManager.contentsEqual(atPath: source.path, andPath: destination.path) {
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
            // A rename, so a server already running from the old copy keeps
            // its file until it exits.
            if fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(
                    destination,
                    withItemAt: staged,
                    backupItemName: nil,
                    options: [.usingNewMetadataOnly]
                )
            } else {
                try fileManager.moveItem(at: staged, to: destination)
            }
            try fileManager.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: destination.path)
        } catch {
            return .failed
        }
        return .installed
    }
}
