import Foundation

/// Meaning search for agents: an embedding model the MCP helper uses to
/// match a question to captures worded differently. It's automatic: the app
/// downloads it once an agent is in use, with no switch. The app's part is
/// the download, its repair, the program copy, a status row on Settings >
/// Agent and a Storage line; the helper runs the model (`Tools/TranscriptedMCP`).
enum AgentSearchFeature {
    /// True since the bundled llama-server is the build that loads this
    /// model (llama.cpp b11452, `docs/llama-server-provenance.md`). The one
    /// place to turn the whole feature off again.
    static let bundledServerCanLoadSearchModel = true
}

extension PinnedModelAsset {
    /// EmbeddingGemma 2, Q8_0 (Apache-2.0, not gated). The helper checks the
    /// same size and sha256 before it starts the model; its copy is
    /// `EmbeddingModelPin.embeddingGemma2`, and
    /// `scripts/dev/check-synced-copies.py` fails when the two drift.
    static let agentSearch = PinnedModelAsset(
        identifier: "embeddinggemma-2-q8_0",
        repository: "ggml-org/embeddinggemma-2-GGUF",
        revision: "6ea3e3a309d12a4779cfda98b8c19800d2d5da71",
        fileName: "embeddinggemma-2-Q8_0.gguf",
        expectedBytes: 309_855_456,
        sha256: "2188ac1deca4b77dffefd603c2776a9d76d9d74ec01841392982ebb840b09135"
    )
}

/// Agent search's files under one support root (the real Application
/// Support folder in use, a temp folder in tests). The MCP helper reads the
/// same paths (`EmbeddingLayout` in `Tools/TranscriptedMCP`), so they change
/// in lockstep with it; `scripts/dev/check-synced-copies.py` compares these
/// four literals with the helper's.
struct AgentSearchPaths: Equatable, Sendable {
    /// Relative to the support root.
    static let modelsFolderPath = "models/agent-search"
    static let programPath = "mcp/llama-server"
    static let wantedMarkerPath = "mcp/embedding-server/wanted"
    static let modelFailurePath = "mcp/embedding-server/model-failure.json"

    let supportRoot: URL

    init(supportRoot: URL = FileManager.default.transcriptedAppSupportRootURL) {
        self.supportRoot = supportRoot
    }

    /// `models/agent-search`: the folder the model-cache inventory measures
    /// and removes.
    var modelsDirectory: URL {
        supportRoot.appendingPathComponent(Self.modelsFolderPath, isDirectory: true)
    }

    /// `models/agent-search/embeddinggemma-2-Q8_0.gguf`. Present with the
    /// pinned size means the helper may use it.
    var modelURL: URL {
        modelsDirectory.appendingPathComponent(PinnedModelAsset.agentSearch.fileName, isDirectory: false)
    }

    var mcpDirectory: URL { supportRoot.appendingPathComponent("mcp", isDirectory: true) }

    /// The helper the app installs for every agent client.
    var installedHelperURL: URL {
        mcpDirectory.appendingPathComponent(ClaudeDesktopIntegrationInstaller.helperBinaryName, isDirectory: false)
    }

    /// The embedding program the helper runs, copied there by the app.
    var programURL: URL {
        supportRoot.appendingPathComponent(Self.programPath, isDirectory: false)
    }

    /// The helper touches this when a search ran without the model.
    var wantedMarkerURL: URL {
        supportRoot.appendingPathComponent(Self.wantedMarkerPath, isDirectory: false)
    }

    /// The helper writes this when the model on disk failed its hash. Only
    /// its existence matters to the app, which then hashes the model again
    /// itself (`AgentSearchModelController`); the app never reads it.
    var modelFailureURL: URL {
        supportRoot.appendingPathComponent(Self.modelFailurePath, isDirectory: false)
    }

    /// The store for the pinned model, laid out as the helper expects:
    /// the file sits directly in `models/agent-search/`. Its partial file
    /// carries the pin (`PinnedModelStore.pinnedPartialFileName`).
    func modelStore(
        asset: PinnedModelAsset,
        fetcher: any PinnedModelFetching = URLSessionPinnedModelFetcher(),
        availableDiskSpace: @escaping @Sendable (URL) -> Int64? = PinnedModelStore.defaultDiskSpace,
        retryDelays: [Duration] = [.seconds(2), .seconds(8), .seconds(30)],
        waitForOtherDownload: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(1)) }
    ) -> PinnedModelStore {
        PinnedModelStore(
            asset: asset,
            rootDirectory: modelsDirectory,
            modelDirectory: modelsDirectory,
            modelFileName: asset.fileName,
            fetcher: fetcher,
            availableDiskSpace: availableDiskSpace,
            retryDelays: retryDelays,
            waitForOtherDownload: waitForOtherDownload
        )
    }
}

/// Preference for Smart search (EmbeddingGemma 2).
///
/// Zero-cost until an agent is connected: off when no agent is connected and
/// no model is on disk. Once an agent is connected (or a model is already on
/// disk), Smart search turns on automatically unless the user explicitly turns
/// it off from Transcripted › Agent (`ⓘ` › Turn off & free 310 MB).
enum AgentSearchPreferences {
    static let enabledKey = "agentSearchModelEnabled"

    static func isEnabled(
        userDefaults: UserDefaults = .standard,
        modelInstalledOnDisk: Bool = false,
        agentConnected: Bool = false
    ) -> Bool {
        if let explicit = userDefaults.object(forKey: enabledKey) as? Bool {
            return explicit
        }
        return modelInstalledOnDisk || agentConnected
    }

    static func explicitOptOut(userDefaults: UserDefaults = .standard) -> Bool {
        (userDefaults.object(forKey: enabledKey) as? Bool) == false
    }

    static func setEnabled(_ enabled: Bool, userDefaults: UserDefaults = .standard) {
        userDefaults.set(enabled, forKey: enabledKey)
    }
}

/// When the model is worth downloading: only for someone who uses an agent,
/// and only once the helper will be able to run it.
enum AgentSearchUsePolicy {
    /// True when the app installed the helper for an agent client (the
    /// install and refresh paths copy the program), or a helper left the
    /// marker saying a search ran without the model. The marker alone can
    /// come from a helper the app never installed (an agent pointed by hand
    /// at the app bundle's helper or a development build), so then the
    /// program is copied to `mcp/llama-server` first, with the same checked
    /// copy the install makes, and the agent counts only if that copy is in
    /// place. Otherwise the model would download and never be used.
    static func agentIsInUse(
        paths: AgentSearchPaths,
        bundledHelperURL: URL?,
        featureAvailable: Bool = AgentSearchFeature.bundledServerCanLoadSearchModel,
        fileManager: FileManager = .default
    ) -> Bool {
        if fileManager.fileExists(atPath: paths.installedHelperURL.path) { return true }
        guard fileManager.fileExists(atPath: paths.wantedMarkerURL.path) else { return false }
        let outcome = AgentSearchProgramSync.sync(
            bundledHelperURL: bundledHelperURL,
            programURL: paths.programURL,
            featureAvailable: featureAvailable,
            fileManager: fileManager
        )
        return outcome == .installed || outcome == .unchanged
    }
}
