import CryptoKit
import Foundation

func testAgentSearchModel() async {
    let good = Data("GGUF".utf8) + Data((0..<4_092).map { UInt8($0 % 241) })
    let goodHash = SHA256.hash(data: good).map { String(format: "%02x", $0) }.joined()
    let tinyAsset = PinnedModelAsset(
        identifier: "tiny-search", repository: "example/tiny", revision: "def456",
        fileName: "tiny-search.gguf", expectedBytes: Int64(good.count), sha256: goodHash
    )

    runSuite("Agent search stays off until the bundled server can load its model") {
        assertFalse(AgentSearchFeature.bundledServerCanLoadSearchModel)
    }

    runSuite("The agent search model is pinned to one revision, size and sha256 on huggingface.co") {
        let pin = PinnedModelAsset.agentSearch
        assertEqual(pin.expectedBytes, 309_855_456)
        assertEqual(pin.sha256, "2188ac1deca4b77dffefd603c2776a9d76d9d74ec01841392982ebb840b09135")
        assertEqual(
            pin.downloadURL.absoluteString,
            "https://huggingface.co/ggml-org/embeddinggemma-2-GGUF/resolve/6ea3e3a309d12a4779cfda98b8c19800d2d5da71/embeddinggemma-2-Q8_0.gguf"
        )
        assertTrue(PinnedModelNetworkPolicy.allows(pin.downloadURL))
    }

    runSuite("Agent search files sit where the MCP helper looks for them") {
        let root = URL(fileURLWithPath: "/tmp/fictional-support-root", isDirectory: true)
        let paths = AgentSearchPaths(supportRoot: root)
        assertEqual(paths.modelURL.path, "/tmp/fictional-support-root/models/agent-search/embeddinggemma-2-Q8_0.gguf")
        assertEqual(paths.programURL.path, "/tmp/fictional-support-root/mcp/llama-server")
        assertEqual(paths.installedHelperURL.path, "/tmp/fictional-support-root/mcp/transcripted-mcp")
        assertEqual(paths.wantedMarkerURL.path, "/tmp/fictional-support-root/mcp/embedding-server/wanted")
        let store = paths.modelStore()
        assertEqual(store.modelURL, paths.modelURL, "the store installs the model at the helper's path")
        assertEqual(store.partialURL.deletingLastPathComponent(), paths.modelsDirectory, "the partial stays in the feature's folder")
    }

    await runSuite("An agent search download is checked before it is moved into place") {
        let root = temporarySupportRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AgentSearchPaths(supportRoot: root)
        let store = paths.modelStore(asset: tinyAsset, fetcher: SearchServingFetcher(body: good), retryDelays: [])
        do { try await store.download { _, _ in } } catch { assertTrue(false, "download failed: \(error)") }
        assertTrue(store.isInstalled)
        assertEqual(store.modelURL.deletingLastPathComponent(), paths.modelsDirectory)
        assertFalse(FileManager.default.fileExists(atPath: store.partialURL.path), "the partial is promoted")
    }

    await runSuite("A failed check deletes the partial agent search download and installs nothing") {
        let root = temporarySupportRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var bad = good
        bad[300] ^= 0xFF
        let store = AgentSearchPaths(supportRoot: root)
            .modelStore(asset: tinyAsset, fetcher: SearchServingFetcher(body: bad), retryDelays: [])
        var failure: PinnedModelFailure?
        do { try await store.download { _, _ in } } catch { failure = error as? PinnedModelFailure }
        assertEqual(failure, .checksumMismatch)
        assertFalse(FileManager.default.fileExists(atPath: store.modelURL.path))
        assertFalse(FileManager.default.fileExists(atPath: store.partialURL.path), "bad bytes are deleted")
    }

    await runSuite("A cut-off agent search download resumes where it stopped") {
        let root = temporarySupportRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AgentSearchPaths(supportRoot: root)
        let short = paths.modelStore(asset: tinyAsset, fetcher: SearchServingFetcher(body: good.prefix(1_500)), retryDelays: [])
        try? await short.download { _, _ in }
        assertEqual(short.partialBytes, 1_500, "a cut-off download keeps its partial")
        let fetcher = SearchServingFetcher(body: good)
        let resumed = paths.modelStore(asset: tinyAsset, fetcher: fetcher, retryDelays: [])
        do { try await resumed.download { _, _ in } } catch { assertTrue(false, "resume failed: \(error)") }
        assertEqual(fetcher.rangeHeaders, ["bytes=1500-"])
        assertTrue(resumed.isInstalled)
    }

    runSuite("Better search for agents is on unless someone turned it off") {
        let suite = "agent-search-prefs-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        assertTrue(AgentSearchPreferences.isEnabled(userDefaults: defaults))
        AgentSearchPreferences.setEnabled(false, userDefaults: defaults)
        assertFalse(AgentSearchPreferences.isEnabled(userDefaults: defaults))
    }

    runSuite("An agent counts as in use only after the helper is installed or a helper asked for the model") {
        let root = temporarySupportRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AgentSearchPaths(supportRoot: root)
        assertFalse(AgentSearchUsePolicy.agentIsInUse(paths: paths), "nobody connected an agent")

        touch(paths.wantedMarkerURL)
        assertTrue(AgentSearchUsePolicy.agentIsInUse(paths: paths), "a helper searched without the model")
        try? FileManager.default.removeItem(at: paths.wantedMarkerURL)

        touch(paths.installedHelperURL)
        assertTrue(AgentSearchUsePolicy.agentIsInUse(paths: paths), "the app installed the helper")
    }

    runSuite("The model cache inventory measures the agent search model and counts it as reclaimable only when asked") {
        let root = temporarySupportRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AgentSearchPaths(supportRoot: root)
        try? FileManager.default.createDirectory(at: paths.modelsDirectory, withIntermediateDirectories: true)
        try? Data(repeating: 7, count: 2_048).write(to: paths.modelURL)
        let empty = root.appendingPathComponent("empty", isDirectory: true)
        let snapshot = ModelCacheInventory.snapshot(
            fluidAudioModelsDirectory: empty,
            transcriptedCacheDirectory: empty,
            whisperModelsDirectory: empty,
            meetingTitlesModelsDirectory: empty,
            writingModelsDirectory: empty,
            agentSearchModelsDirectory: paths.modelsDirectory
        )
        assertEqual(snapshot.agentSearchModelBytes, 2_048)
        assertEqual(snapshot.totalKnownBytes, 2_048)
        assertEqual(snapshot.reclaimableBytes(includeWhisper: false), 0, "in use: Free up space leaves it")
        assertEqual(snapshot.reclaimableBytes(includeWhisper: false, includeAgentSearch: true), 2_048)
    }

    runSuite("Removing the agent search model deletes only its folder") {
        let root = temporarySupportRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AgentSearchPaths(supportRoot: root)
        let models = root.appendingPathComponent("models", isDirectory: true)
        try? FileManager.default.createDirectory(at: paths.modelsDirectory, withIntermediateDirectories: true)
        try? Data(repeating: 1, count: 512).write(to: paths.modelURL)
        let titles = models.appendingPathComponent("meeting-titles", isDirectory: true)
        try? FileManager.default.createDirectory(at: titles, withIntermediateDirectories: true)
        let neighbor = titles.appendingPathComponent("keep.gguf")
        try? Data("keep".utf8).write(to: neighbor)

        let result = try? ModelCacheInventory.removeAgentSearchModels(modelsRootDirectory: models)
        assertEqual(result?.removedBytes, 512)
        assertEqual(result?.removedNames, ["agent search model"])
        assertFalse(FileManager.default.fileExists(atPath: paths.modelsDirectory.path))
        assertTrue(FileManager.default.fileExists(atPath: neighbor.path), "other models stay")
    }

    runSuite("Removing the agent search model never follows a linked folder") {
        let root = temporarySupportRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let models = root.appendingPathComponent("models", isDirectory: true)
        let elsewhere = root.appendingPathComponent("elsewhere", isDirectory: true)
        try? FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let precious = elsewhere.appendingPathComponent("precious.txt")
        try? Data("keep".utf8).write(to: precious)
        try? FileManager.default.createSymbolicLink(
            at: models.appendingPathComponent("agent-search", isDirectory: true),
            withDestinationURL: elsewhere
        )
        let result = try? ModelCacheInventory.removeAgentSearchModels(modelsRootDirectory: models)
        assertEqual(result, .empty)
        assertTrue(FileManager.default.fileExists(atPath: precious.path))
    }

    runSuite("Storage lists the agent search model as in use with its own Remove, or as able to go") {
        assertNil(AgentSearchSettingsCopy.storageLine(bytes: 0, featureAvailable: false, isReclaimable: true),
                  "a build without the feature and nothing on disk shows no line")
        assertEqual(AgentSearchSettingsCopy.storageLine(bytes: 0, featureAvailable: true, isReclaimable: false)?.value, "None")
        let inUse = AgentSearchSettingsCopy.storageLine(bytes: 309_855_456, featureAvailable: true, isReclaimable: false)
        assertTrue(inUse?.value.hasSuffix(", in use") == true)
        assertEqual(inUse?.offersRemove, true)
        let off = AgentSearchSettingsCopy.storageLine(bytes: 309_855_456, featureAvailable: true, isReclaimable: true)
        assertTrue(off?.value.hasSuffix(", can go") == true)
        assertEqual(off?.offersRemove, false, "Free up space takes it then")
        let leftover = AgentSearchSettingsCopy.storageLine(bytes: 1_024, featureAvailable: false, isReclaimable: true)
        assertTrue(leftover?.value.hasSuffix(", can go") == true, "an old download in a build without the feature can go")
    }

    runSuite("Free up space says the agent search model goes only when it does") {
        let with = StorageConfirmationPolicy.freeUpSpaceMessage(
            whisperIsSelected: false, removesMeetingTitlesModel: false, removesAgentSearchModel: true
        )
        assertTrue(with.contains("agent search model goes too"))
        let without = StorageConfirmationPolicy.freeUpSpaceMessage(whisperIsSelected: false, removesMeetingTitlesModel: false)
        assertFalse(without.contains("agent search"))
    }

    runSuite("The switch says when it waits for an agent, how far the download is, and why it failed") {
        assertEqual(
            AgentSearchSettingsCopy.state(isEnabled: true, status: .notDownloaded, agentInUse: false),
            .caption("Starts when you connect an agent")
        )
        assertEqual(
            AgentSearchSettingsCopy.state(isEnabled: true, status: .notDownloaded, agentInUse: true),
            .caption("310 MB download")
        )
        assertEqual(AgentSearchSettingsCopy.state(isEnabled: false, status: .notDownloaded, agentInUse: true), .caption("310 MB download"))
        assertEqual(AgentSearchSettingsCopy.state(isEnabled: true, status: .ready, agentInUse: true), .caption("On"))
        if case .progress(let fraction, _) = AgentSearchSettingsCopy.state(
            isEnabled: true, status: .downloading(received: 50, total: 200), agentInUse: true
        ) {
            assertEqual(fraction, 0.25)
        } else {
            assertTrue(false, "a download shows progress")
        }
        assertEqual(
            AgentSearchSettingsCopy.state(isEnabled: true, status: .failed(.insufficientDiskSpace), agentInUse: true),
            .failed("Not enough disk space")
        )
    }
}

private func temporarySupportRoot() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("agent-search-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func touch(_ url: URL) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: url.path, contents: Data())
}

/// Serves `body` (or its tail for a Range request).
private final class SearchServingFetcher: PinnedModelFetching, @unchecked Sendable {
    private let body: Data
    private let lock = NSLock()
    private var ranges: [String] = []

    init(body: Data) { self.body = body }

    var rangeHeaders: [String] { lock.withLock { ranges } }

    func fetch(
        _ request: URLRequest,
        onResponse: @escaping @Sendable (Int, [String: String]) throws -> Void,
        onData: @escaping @Sendable (Data) throws -> Void
    ) async throws {
        let range = request.value(forHTTPHeaderField: "Range")
        lock.withLock { if let range { ranges.append(range) } }
        if let range, let start = Int(range.dropFirst("bytes=".count).dropLast()) {
            try onResponse(206, ["Content-Range": "bytes \(start)-\(body.count - 1)/\(body.count)"])
            try onData(body.subdata(in: start..<body.count))
        } else {
            try onResponse(200, [:])
            try onData(body)
        }
    }
}
