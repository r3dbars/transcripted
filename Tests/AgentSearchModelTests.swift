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
        assertEqual(paths.modelFailureURL.path, "/tmp/fictional-support-root/mcp/embedding-server/model-failure.json")
        let store = paths.modelStore(asset: .agentSearch)
        assertEqual(store.modelURL, paths.modelURL, "the store installs the model at the helper's path")
        assertEqual(store.partialURL.deletingLastPathComponent(), paths.modelsDirectory, "the partial stays in the feature's folder")
    }

    await runSuite("A partial left by an older agent search pin is never resumed, and goes once the new pin is in") {
        let root = temporarySupportRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AgentSearchPaths(supportRoot: root)
        let older = Data("GGUF".utf8) + Data((0..<4_092).map { UInt8(($0 * 7) % 233) })
        let olderAsset = PinnedModelAsset(
            identifier: "tiny-search", repository: "example/tiny", revision: "old111",
            fileName: "tiny-search.gguf", expectedBytes: Int64(older.count),
            sha256: SHA256.hash(data: older).map { String(format: "%02x", $0) }.joined()
        )
        let cutOff = paths.modelStore(asset: olderAsset, fetcher: SearchServingFetcher(body: older.prefix(1_500)), retryDelays: [])
        try? await cutOff.download { _, _ in }
        assertEqual(cutOff.partialBytes, 1_500, "the older pin left half a download")

        let fetcher = SearchServingFetcher(body: good)
        let current = paths.modelStore(asset: tinyAsset, fetcher: fetcher, retryDelays: [])
        assertEqual(current.partialBytes, 0, "the new pin doesn't see the older pin's bytes")
        do { try await current.download { _, _ in } } catch { assertTrue(false, "download failed: \(error)") }
        assertEqual(fetcher.rangeHeaders, [], "it starts from the first byte")
        assertTrue(current.isInstalled)
        assertEqual(try? current.openVerifiedModel().readToEnd(), good)
        assertFalse(FileManager.default.fileExists(atPath: cutOff.partialURL.path), "the older pin's partial is gone")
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

    runSuite("Better search for agents is on unless support turned it off with defaults write") {
        let suite = "agent-search-prefs-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        assertTrue(AgentSearchPreferences.isEnabled(userDefaults: defaults))
        defaults.set(false, forKey: "agentSearchModelEnabled")
        assertFalse(AgentSearchPreferences.isEnabled(userDefaults: defaults))
        defaults.removeObject(forKey: "agentSearchModelEnabled")
        assertTrue(AgentSearchPreferences.isEnabled(userDefaults: defaults), "deleting the key turns it back on")
    }

    runSuite("An agent counts as in use only after the helper is installed or a helper asked for the model") {
        let root = temporarySupportRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AgentSearchPaths(supportRoot: root)
        let bundledHelper = writeBundledProgram(in: root, text: "program v1")
        func inUse() -> Bool {
            AgentSearchUsePolicy.agentIsInUse(paths: paths, bundledHelperURL: bundledHelper, featureAvailable: true)
        }
        assertFalse(inUse(), "nobody connected an agent")

        touch(paths.wantedMarkerURL)
        assertTrue(inUse(), "a helper searched without the model")
        try? FileManager.default.removeItem(at: paths.wantedMarkerURL)

        touch(paths.installedHelperURL)
        assertTrue(inUse(), "the app installed the helper")
    }

    runSuite("A helper the app never installed gets the program before its request counts") {
        let root = temporarySupportRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AgentSearchPaths(supportRoot: root)
        let bundledHelper = writeBundledProgram(in: root, text: "program v1")
        touch(paths.wantedMarkerURL)
        assertFalse(FileManager.default.fileExists(atPath: paths.installedHelperURL.path), "no installed helper")

        assertTrue(AgentSearchUsePolicy.agentIsInUse(paths: paths, bundledHelperURL: bundledHelper, featureAvailable: true))
        assertEqual(try? String(contentsOf: paths.programURL, encoding: .utf8), "program v1", "the program is where the helper runs it")
        assertTrue(AgentSearchProgramSync.helperCanRun(paths.programURL))
    }

    runSuite("A helper's request alone doesn't count when the program can't be put where the helper runs it") {
        let root = temporarySupportRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AgentSearchPaths(supportRoot: root)
        touch(paths.wantedMarkerURL)
        let helperWithoutProgram = root.appendingPathComponent("Bundle/Contents/Helpers/transcripted-mcp")
        assertFalse(AgentSearchUsePolicy.agentIsInUse(paths: paths, bundledHelperURL: helperWithoutProgram, featureAvailable: true),
                    "this build has no program")
        assertFalse(AgentSearchUsePolicy.agentIsInUse(paths: paths, bundledHelperURL: nil, featureAvailable: true),
                    "no bundled helper at all")
        assertFalse(FileManager.default.fileExists(atPath: paths.programURL.path))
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

    runSuite("Storage lists the agent search model with its size, as in use or able to go") {
        assertNil(AgentSearchSettingsCopy.storageLine(bytes: 0, featureAvailable: false, isReclaimable: true),
                  "a build without the feature and nothing on disk shows no line")
        assertEqual(AgentSearchSettingsCopy.storageLine(bytes: 0, featureAvailable: true, isReclaimable: false), "None")
        let size = ModelCacheInventory.formattedByteCount(309_855_456)
        assertEqual(AgentSearchSettingsCopy.storageLine(bytes: 309_855_456, featureAvailable: true, isReclaimable: false),
                    "\(size), in use")
        assertEqual(AgentSearchSettingsCopy.storageLine(bytes: 309_855_456, featureAvailable: true, isReclaimable: true),
                    "\(size), can go")
        assertEqual(AgentSearchSettingsCopy.storageLine(bytes: 1_024, featureAvailable: false, isReclaimable: true),
                    "\(ModelCacheInventory.formattedByteCount(1_024)), can go", "an old download in a build without the feature can go")
    }

    runSuite("Free up space says the agent search model goes only when it does, and never points at a switch") {
        let with = StorageConfirmationPolicy.freeUpSpaceMessage(
            whisperIsSelected: false, removesMeetingTitlesModel: false, removesAgentSearchModel: true
        )
        assertTrue(with.hasSuffix(" The agent search model goes too, since no agent is connected. It downloads again by itself when you connect one."))
        let without = StorageConfirmationPolicy.freeUpSpaceMessage(whisperIsSelected: false, removesMeetingTitlesModel: false)
        assertFalse(without.contains("agent search"))
        let leftover = StorageConfirmationPolicy.freeUpSpaceMessage(
            whisperIsSelected: false, removesMeetingTitlesModel: false,
            removesAgentSearchModel: true, agentSearchIsAvailable: false
        )
        assertTrue(leftover.hasSuffix(" A leftover agent search model goes too. This version of Transcripted doesn't use it."))
        for message in [with, leftover] {
            assertFalse(message.contains("Better search for agents"))
            assertFalse(message.contains("turn"), "no switch to turn on or off")
        }
    }

    runSuite("The status row says how far the download is, that it's waiting or on, and why it failed") {
        assertEqual(AgentSearchSettingsCopy.state(status: .downloading(received: 124_000_000, total: 309_855_456)),
                    .progress(Double(124_000_000) / Double(309_855_456), "124 MB of 310 MB"))
        assertEqual(AgentSearchSettingsCopy.state(status: .downloading(received: 0, total: 309_855_456)),
                    .progress(0, "0 MB of 310 MB"))
        assertEqual(AgentSearchSettingsCopy.state(status: .waitingForNetwork), .caption("Waiting for Wi-Fi"))
        assertEqual(AgentSearchSettingsCopy.state(status: .ready), .caption("On for your agents"))
        assertEqual(AgentSearchSettingsCopy.state(status: .notDownloaded), .caption("Not downloaded yet"))
        assertEqual(AgentSearchSettingsCopy.state(status: .failed(.insufficientDiskSpace)), .failed("Not enough disk space"))
        assertEqual(AgentSearchSettingsCopy.state(status: .failed(.checksumMismatch)), .failed("Download was damaged"))
    }

    runSuite("The status row shows only once an agent is in use or a download or the model exists") {
        func shows(_ status: AgentSearchModelController.ModelStatus, agent: Bool, enabled: Bool = true, feature: Bool = true) -> Bool {
            AgentSearchSettingsCopy.showsRow(featureAvailable: feature, isEnabled: enabled, status: status, agentInUse: agent)
        }
        assertFalse(shows(.notDownloaded, agent: false), "nobody connected an agent")
        assertTrue(shows(.notDownloaded, agent: true))
        assertTrue(shows(.downloading(received: 1, total: 2), agent: false))
        assertTrue(shows(.ready, agent: false), "the model is on disk")
        assertTrue(shows(.failed(.offline), agent: true))
        assertTrue(shows(.waitingForNetwork, agent: true))
        assertFalse(shows(.ready, agent: true, enabled: false), "the support-only setting is never shown")
        assertFalse(shows(.ready, agent: true, feature: false), "a build without the feature shows nothing")
    }

    runSuite("The row's words describe an automatic download, not a choice") {
        let info = AgentSearchSettingsCopy.info
        assertTrue(info.contains("310 MB"))
        assertTrue(info.contains("by itself"))
        assertTrue(info.contains("runs on this Mac"))
        assertFalse(info.contains("Turning"), "nothing to turn on or off")
    }
}

private func temporarySupportRoot() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("agent-search-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// A fake app bundle's `Contents/Helpers` with an executable program; returns
/// the bundled helper's URL (the helper itself isn't needed).
private func writeBundledProgram(in root: URL, text: String) -> URL {
    let helpers = root.appendingPathComponent("Bundle/Contents/Helpers", isDirectory: true)
    try? FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
    let program = helpers.appendingPathComponent("llama-server")
    try? text.write(to: program, atomically: true, encoding: .utf8)
    try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: program.path)
    return helpers.appendingPathComponent("transcripted-mcp")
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
