import CryptoKit
import Foundation

@MainActor
func testAgentSearchModelController() async {
    let good = Data("GGUF".utf8) + Data((0..<8_188).map { UInt8($0 % 239) })
    let goodHash = SHA256.hash(data: good).map { String(format: "%02x", $0) }.joined()
    let tinyAsset = PinnedModelAsset(
        identifier: "tiny-search", repository: "example/tiny", revision: "def456",
        fileName: "tiny-search.gguf", expectedBytes: Int64(good.count), sha256: goodHash
    )

    await runSuite("With the feature switched off, nothing downloads and the marker is never checked") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good), featureAvailable: false)
        defer { fixture.cleanUp() }
        fixture.useAgent()
        let controller = fixture.controller()
        controller.launch()
        controller.checkForAgentUse()
        controller.setEnabled(false)
        await controller.waitUntilIdle()
        assertEqual(fixture.fetcher.requestCount, 0, "no download")
        assertEqual(fixture.useChecks.count, 0, "no use or marker check")
        assertTrue(AgentSearchPreferences.isEnabled(userDefaults: fixture.defaults), "the hidden switch doesn't change")
        assertFalse(controller.modelIsInUse)
    }

    await runSuite("Someone who never connects an agent never downloads the model") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good))
        defer { fixture.cleanUp() }
        let controller = fixture.controller()
        controller.launch()
        controller.checkForAgentUse()
        await controller.waitUntilIdle()
        assertEqual(fixture.fetcher.requestCount, 0)
        assertEqual(controller.modelStatus, .notDownloaded)
        assertTrue(controller.isEnabled, "the switch is on by default")
    }

    await runSuite("At launch, with an agent in use, the model downloads and is ready") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good))
        defer { fixture.cleanUp() }
        fixture.useAgent()
        let controller = fixture.controller()
        controller.launch()
        await controller.waitUntilIdle()
        assertEqual(controller.modelStatus, .ready)
        assertTrue(FileManager.default.fileExists(atPath: fixture.paths.modelsDirectory.appendingPathComponent("tiny-search.gguf").path))
    }

    await runSuite("Opening Settings after an agent appears starts the download") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good))
        defer { fixture.cleanUp() }
        let controller = fixture.controller()
        controller.launch()
        await controller.waitUntilIdle()
        assertEqual(fixture.fetcher.requestCount, 0)
        fixture.useAgent()
        controller.checkForAgentUse()
        await controller.waitUntilIdle()
        assertEqual(fixture.fetcher.requestCount, 1)
        assertEqual(controller.modelStatus, .ready)
    }

    await runSuite("Turning the switch off cancels the download and removes the model") {
        let fetcher = ControllerFetcher(body: good, stallsFirstFetch: true)
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: fetcher)
        defer { fixture.cleanUp() }
        fixture.useAgent()
        let controller = fixture.controller()
        controller.launch()
        while !fetcher.hasStalled { try? await Task.sleep(for: .milliseconds(2)) }
        assertTrue(fixture.store.partialBytes > 0, "part of the model arrived")
        controller.setEnabled(false)
        await controller.waitUntilIdle()
        assertFalse(controller.isEnabled)
        assertFalse(AgentSearchPreferences.isEnabled(userDefaults: fixture.defaults), "off is saved")
        assertEqual(controller.modelStatus, .notDownloaded)
        assertFalse(FileManager.default.fileExists(atPath: fixture.paths.modelsDirectory.path), "the partial is gone")
    }

    await runSuite("Turning the switch off removes a downloaded model, and back on downloads it again") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good))
        defer { fixture.cleanUp() }
        fixture.useAgent()
        let controller = fixture.controller()
        controller.launch()
        await controller.waitUntilIdle()
        assertTrue(fixture.store.isInstalled)
        controller.setEnabled(false)
        await controller.waitUntilIdle()
        assertFalse(fixture.store.isInstalled)
        controller.setEnabled(true)
        await controller.waitUntilIdle()
        assertTrue(fixture.store.isInstalled)
        assertEqual(fixture.fetcher.requestCount, 2)
    }

    await runSuite("Removing the model from Storage turns the switch off") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good))
        defer { fixture.cleanUp() }
        fixture.useAgent()
        let controller = fixture.controller()
        controller.launch()
        await controller.waitUntilIdle()
        assertTrue(controller.modelIsInUse)
        let result = try? await controller.removeModel()
        assertEqual(result?.removedBytes, Int64(good.count))
        assertFalse(controller.isEnabled)
        assertFalse(AgentSearchPreferences.isEnabled(userDefaults: fixture.defaults))
        assertFalse(fixture.store.isInstalled)
        controller.checkForAgentUse()
        await controller.waitUntilIdle()
        assertEqual(fixture.fetcher.requestCount, 1, "it doesn't come back on its own")
    }

    await runSuite("A failed download shows why, waits for Try again in Settings, and tries again at launch") {
        let fetcher = ControllerFetcher(body: good, status: 403)
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: fetcher)
        defer { fixture.cleanUp() }
        fixture.useAgent()
        let controller = fixture.controller()
        controller.launch()
        await controller.waitUntilIdle()
        assertEqual(controller.modelStatus, .failed(.serverRejectedRequest))
        controller.checkForAgentUse()
        await controller.waitUntilIdle()
        assertEqual(fetcher.requestCount, 1, "opening Settings doesn't retry a failure")

        fetcher.status = 200
        controller.retry()
        await controller.waitUntilIdle()
        assertEqual(controller.modelStatus, .ready, "Try again downloads it")

        let relaunchFetcher = ControllerFetcher(body: good, status: 403)
        let second = ControllerFixture(asset: tinyAsset, fetcher: relaunchFetcher)
        defer { second.cleanUp() }
        second.useAgent()
        let failing = second.controller()
        failing.launch()
        await failing.waitUntilIdle()
        relaunchFetcher.status = 200
        failing.launch()
        await failing.waitUntilIdle()
        assertEqual(failing.modelStatus, .ready, "the next launch tries again")
    }
}

@MainActor
private final class ControllerFixture {
    let root: URL
    let paths: AgentSearchPaths
    let fetcher: ControllerFetcher
    let store: PinnedModelStore
    let defaults: UserDefaults
    let suite: String
    let featureAvailable: Bool
    final class Checks { var count = 0 }
    let useChecks = Checks()

    init(asset: PinnedModelAsset, fetcher: ControllerFetcher, featureAvailable: Bool = true) {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-search-controller-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        paths = AgentSearchPaths(supportRoot: root)
        self.fetcher = fetcher
        store = paths.modelStore(asset: asset, fetcher: fetcher, availableDiskSpace: { _ in nil }, retryDelays: [])
        suite = "agent-search-controller-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        self.featureAvailable = featureAvailable
    }

    /// The app installed the helper for a client.
    func useAgent() {
        try? FileManager.default.createDirectory(at: paths.mcpDirectory, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: paths.installedHelperURL.path, contents: Data("#!/bin/sh\n".utf8))
    }

    func controller() -> AgentSearchModelController {
        let paths = self.paths
        let checks = useChecks
        return AgentSearchModelController(
            store: store,
            defaults: defaults,
            isFeatureAvailable: featureAvailable,
            agentIsInUse: {
                checks.count += 1
                return AgentSearchUsePolicy.agentIsInUse(paths: paths)
            }
        )
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: suite)
    }
}

/// Serves `body` with `status`. With `stallsFirstFetch`, the first fetch
/// writes half the body and then waits until it is cancelled, like a slow
/// connection.
private final class ControllerFetcher: PinnedModelFetching, @unchecked Sendable {
    private let body: Data
    private let lock = NSLock()
    private var requests = 0
    private var stalled = false
    private let stallsFirstFetch: Bool
    private var currentStatus: Int

    init(body: Data, status: Int = 200, stallsFirstFetch: Bool = false) {
        self.body = body
        self.currentStatus = status
        self.stallsFirstFetch = stallsFirstFetch
    }

    var requestCount: Int { lock.withLock { requests } }
    var hasStalled: Bool { lock.withLock { stalled } }
    var status: Int {
        get { lock.withLock { currentStatus } }
        set { lock.withLock { currentStatus = newValue } }
    }

    func fetch(
        _ request: URLRequest,
        onResponse: @escaping @Sendable (Int, [String: String]) throws -> Void,
        onData: @escaping @Sendable (Data) throws -> Void
    ) async throws {
        let (shouldStall, status): (Bool, Int) = lock.withLock {
            requests += 1
            return (stallsFirstFetch && requests == 1, currentStatus)
        }
        guard status == 200 else {
            try onResponse(status, [:])
            return
        }
        if shouldStall {
            try onResponse(200, [:])
            try onData(body.prefix(body.count / 2))
            lock.withLock { stalled = true }
            while true {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        if let range = request.value(forHTTPHeaderField: "Range"), let start = Int(range.dropFirst("bytes=".count).dropLast()) {
            try onResponse(206, ["Content-Range": "bytes \(start)-\(body.count - 1)/\(body.count)"])
            try onData(body.subdata(in: start..<body.count))
        } else {
            try onResponse(200, [:])
            try onData(body)
        }
    }
}
