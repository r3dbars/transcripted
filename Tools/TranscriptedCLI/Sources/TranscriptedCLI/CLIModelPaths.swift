import Darwin
import Foundation

/// Resolve bundled models from this executable before looking for an installed
/// app. A packaged helper must keep working when its entire .app is relocated.
enum CLIModelPaths {
    static var executableURL: URL? {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        var path = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&path, &size) == 0 else { return nil }
        return URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath()
    }

    /// `Transcripted.app/Contents` when this executable is the app's bundled
    /// helper (`Contents/Helpers/transcripted-cli`), else nil.
    static func containingAppContents(executableURL: URL? = executableURL) -> URL? {
        guard let executableURL else { return nil }
        let helperDirectory = executableURL.resolvingSymlinksInPath().deletingLastPathComponent()
        let contents = helperDirectory.deletingLastPathComponent()
        guard helperDirectory.lastPathComponent == "Helpers",
              contents.lastPathComponent == "Contents",
              contents.deletingLastPathComponent().pathExtension == "app" else { return nil }
        return contents
    }

    static func bundledResourceDirectories(
        executableURL: URL? = executableURL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        var directories: [URL] = []
        if let contents = containingAppContents(executableURL: executableURL) {
            directories.append(contents.appendingPathComponent("Resources", isDirectory: true))
        }
        directories += [
            URL(fileURLWithPath: "/Applications/Transcripted.app/Contents/Resources", isDirectory: true),
            homeDirectory.appendingPathComponent("Applications/Transcripted.app/Contents/Resources", isDirectory: true),
        ]
        var seen = Set<String>()
        return directories.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }
}

/// `--version`: the containing app's version when this is the app's bundled
/// helper, so a bug report names the build. A standalone `swift build` has no
/// app around it and keeps the package's own version.
enum CLIVersion {
    static let standalone = "0.1.0"

    static var current: String { version(executableURL: CLIModelPaths.executableURL) }

    static func version(executableURL: URL?) -> String {
        guard let contents = CLIModelPaths.containingAppContents(executableURL: executableURL),
              let data = try? Data(contentsOf: contents.appendingPathComponent("Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let short = (info["CFBundleShortVersionString"] as? String)?.trimmingCharacters(in: .whitespaces),
              !short.isEmpty else { return standalone }
        let build = (info["CFBundleVersion"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        return build.isEmpty || build == short ? short : "\(short) (\(build))"
    }
}

/// pyannote model folder rules shared by `diarize`, `batch` and `import-audio`.
/// FluidAudio appends `speaker-diarization` to the folder passed to
/// `OfflineDiarizerModels.load(from:)`, so every path here is that parent.
enum CLIDiarizationModels {
    static let requiredPaths = [
        "Segmentation.mlmodelc", "Embedding.mlmodelc", "FBank.mlmodelc",
        "PldaRho.mlmodelc", "plda-parameters.json", "xvector-transform.json"
    ]

    /// The app's bundled pyannote models, first complete copy wins. Never the
    /// user's cache.
    static func bundled(
        in resourceDirectories: [URL] = CLIModelPaths.bundledResourceDirectories()
    ) -> URL? {
        resourceDirectories.map { resources in
            resources.appendingPathComponent("offline-diarizer-models", isDirectory: true)
        }.first { complete(at: $0.appendingPathComponent("speaker-diarization", isDirectory: true)) }
    }

    /// The folder to hand FluidAudio when someone names the model folder
    /// itself. Passing `speaker-diarization` as is would make FluidAudio create
    /// a second one inside it, which breaks a signed app's signature.
    static func loadRoot(for directory: URL) -> URL {
        directory.lastPathComponent == "speaker-diarization"
            ? directory.deletingLastPathComponent() : directory
    }

    /// `loadRoot(for:)` when it holds a complete model set, else nil.
    static func fluidAudioRoot(for directory: URL) -> URL? {
        let root = loadRoot(for: directory)
        let models = root.appendingPathComponent("speaker-diarization", isDirectory: true)
        return complete(at: models) ? root : nil
    }

    static func complete(at directory: URL) -> Bool {
        requiredPaths.allSatisfy { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
    }

    /// Where `diarize` / `batch` load pyannote from: `--models-dir` (either
    /// folder level), else the app's bundled models. nil means FluidAudio's own
    /// cache, downloading on first use.
    static func pyannoteLoadDirectory(
        modelsDir: String?,
        bundledResourceDirectories: [URL] = CLIModelPaths.bundledResourceDirectories()
    ) -> URL? {
        if let modelsDir {
            return loadRoot(for: URL(fileURLWithPath: modelsDir, isDirectory: true))
        }
        return bundled(in: bundledResourceDirectories)
    }
}
