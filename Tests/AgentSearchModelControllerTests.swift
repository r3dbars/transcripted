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

    await runSuite("With the feature switched off, nothing downloads and no use checks run") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good), featureAvailable: false)
        defer { fixture.cleanUp() }
        fixture.useAgent()
        fixture.helperRejectedModel()
        let controller = fixture.controller()
        controller.launch()
        controller.checkForAgentUse()
        controller.enable()
        controller.retry()
        await controller.waitUntilIdle()
        assertEqual(fixture.fetcher.requestCount, 0, "no download")
        assertEqual(fixture.useChecks.count, 0, "no use or marker check")
        assertFalse(controller.modelIsInUse)
    }

    await runSuite("Without a connected agent, launch never downloads or holds the model in use") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good))
        defer { fixture.cleanUp() }
        let controller = fixture.controller()
        controller.launch()
        controller.checkForAgentUse()
        await controller.waitUntilIdle()
        assertFalse(controller.isEnabled, "off when no agent is connected")
        assertEqual(fixture.fetcher.requestCount, 0, "never downloads without a connected agent")
        assertEqual(controller.modelStatus, .notDownloaded)
        assertFalse(controller.modelIsInUse)
    }

    await runSuite("Connecting an agent enables Smart search automatically over Wi-Fi unless explicitly opted out") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good))
        defer { fixture.cleanUp() }
        let controller = fixture.controller()
        controller.enableOnAgentConnect()
        await controller.waitUntilIdle()
        assertTrue(controller.isEnabled)
        assertEqual(controller.modelStatus, .ready)
        assertEqual(fixture.fetcher.costlyNetworksAllowed, [false], "auto-enable on connect avoids costly hotspots")
        assertTrue(controller.modelIsInUse)

        // Explicit opt-out stays off even if another agent is connected later.
        controller.disableAndRemoveModel()
        await controller.waitUntilIdle()
        controller.enableOnAgentConnect()
        await controller.waitUntilIdle()
        assertFalse(controller.isEnabled, "explicit opt-out stays off across future connects")
        assertEqual(fixture.fetcher.requestCount, 1, "must not re-download after explicit opt-out")
    }

    await runSuite("Explicit enable downloads over any network and marks Smarter search ready") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good))
        defer { fixture.cleanUp() }
        let controller = fixture.controller()
        controller.enable()
        await controller.waitUntilIdle()
        assertTrue(controller.isEnabled)
        assertEqual(controller.modelStatus, .ready)
        assertTrue(FileManager.default.fileExists(atPath: fixture.paths.modelsDirectory.appendingPathComponent("tiny-search.gguf").path))
        assertEqual(fixture.fetcher.costlyNetworksAllowed, [true], "explicit opt-in uses any network")
        assertTrue(controller.modelIsInUse)
    }

    await runSuite("Existing installs that already have the model on disk stay enabled on launch") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good))
        defer { fixture.cleanUp() }
        fixture.writeInstalledModel(good)
        let controller = fixture.controller()
        assertTrue(controller.isEnabled, "preserves existing downloaded model")
        assertEqual(controller.modelStatus, .ready)
        assertTrue(controller.modelIsInUse)
        controller.launch()
        await controller.waitUntilIdle()
        assertEqual(fixture.fetcher.requestCount, 0, "already installed, no re-download")
    }

    await runSuite("disableAndRemoveModel cancels an in-flight download and deletes the model directory") {
        let fetcher = ControllerFetcher(body: good, stallsFirstFetch: true)
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: fetcher)
        defer { fixture.cleanUp() }
        let controller = fixture.controller()
        controller.enable()
        while !fetcher.hasStalled { try? await Task.sleep(for: .milliseconds(2)) }
        assertTrue(fixture.store.partialBytes > 0, "part of the model arrived")
        controller.disableAndRemoveModel()
        await controller.waitUntilIdle()
        assertFalse(controller.isEnabled)
        assertEqual(controller.modelStatus, .notDownloaded)
        assertFalse(FileManager.default.fileExists(atPath: fixture.paths.modelsDirectory.path), "the partial is gone")
        assertFalse(controller.modelIsInUse)
        assertEqual(fetcher.requestCount, 1)
    }

    await runSuite("Explicitly turning off removes a downloaded model and stays off across relaunches") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good))
        defer { fixture.cleanUp() }
        let first = fixture.controller()
        first.enable()
        await first.waitUntilIdle()
        assertTrue(fixture.store.isInstalled)

        first.disableAndRemoveModel()
        await first.waitUntilIdle()
        assertFalse(fixture.store.isInstalled, "the model is removed")

        let relaunched = fixture.controller()
        relaunched.launch()
        relaunched.retry()
        relaunched.checkForAgentUse()
        await relaunched.waitUntilIdle()
        assertFalse(relaunched.isEnabled)
        assertEqual(fixture.fetcher.requestCount, 1, "nothing downloads while turned off")
    }

    await runSuite("Free up space removes an old model while Smarter search is off and leaves it alone while on") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good))
        defer { fixture.cleanUp() }
        fixture.writeInstalledModel(good)
        fixture.supportTurnsOff()
        let controller = fixture.controller()
        assertFalse(controller.modelIsInUse)
        let removed = try? await controller.removeModelWhileOff()
        assertEqual(removed?.removedBytes, Int64(good.count))
        assertFalse(fixture.store.isInstalled)

        controller.enable()
        await controller.waitUntilIdle()
        assertTrue(controller.modelIsInUse)
        let kept = try? await controller.removeModelWhileOff()
        assertEqual(kept, .empty)
        assertTrue(fixture.store.isInstalled)
    }

    await runSuite("Free up space removes an old download in a build without the feature") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good), featureAvailable: false)
        defer { fixture.cleanUp() }
        fixture.writeInstalledModel(good)
        let controller = fixture.controller()
        let result = try? await controller.removeModelWhileOff()
        assertEqual(result?.removedBytes, Int64(good.count))
        assertFalse(FileManager.default.fileExists(atPath: fixture.store.modelURL.path))
        assertEqual(fixture.fetcher.requestCount, 0)
    }

    await runSuite("A failed download shows why, waits for Try again, and retries at launch when enabled") {
        let fetcher = ControllerFetcher(body: good, status: 403)
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: fetcher)
        defer { fixture.cleanUp() }
        let controller = fixture.controller()
        controller.enable()
        await controller.waitUntilIdle()
        assertEqual(controller.modelStatus, .failed(.serverRejectedRequest))
        controller.checkForAgentUse()
        await controller.waitUntilIdle()
        assertEqual(fetcher.requestCount, 1, "opening Settings doesn't retry a failure")

        fetcher.status = 200
        controller.retry()
        await controller.waitUntilIdle()
        assertEqual(controller.modelStatus, .ready, "Try again downloads it")
        assertEqual(fetcher.costlyNetworksAllowed.last, true, "Try again may use any network")

        let relaunchFetcher = ControllerFetcher(body: good, status: 403)
        let second = ControllerFixture(asset: tinyAsset, fetcher: relaunchFetcher)
        defer { second.cleanUp() }
        let failing = second.controller()
        failing.enable()
        await failing.waitUntilIdle()
        relaunchFetcher.status = 200
        failing.launch()
        await failing.waitUntilIdle()
        assertEqual(failing.modelStatus, .ready, "the next launch retries an enabled unfinished download")
    }

    await runSuite("Resuming an enabled download on a hotspot waits quietly for Wi-Fi") {
        let fetcher = ControllerFetcher(body: good, onlyCostlyNetwork: true)
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: fetcher)
        defer { fixture.cleanUp() }
        AgentSearchPreferences.setEnabled(true, userDefaults: fixture.defaults)
        let controller = fixture.controller()
        controller.launch()
        await controller.waitUntilIdle()
        assertEqual(controller.modelStatus, .waitingForNetwork, "waiting, not failed")
        controller.checkForAgentUse()
        await controller.waitUntilIdle()
        assertEqual(controller.modelStatus, .waitingForNetwork, "still only a hotspot")
        assertEqual(fetcher.requestCount, 2, "each Settings open tries again")

        fetcher.onlyCostlyNetwork = false
        controller.checkForAgentUse()
        await controller.waitUntilIdle()
        assertEqual(controller.modelStatus, .ready)
        assertEqual(fetcher.costlyNetworksAllowed, [false, false, false], "background resumes stay off costly networks")
    }

    await runSuite("When the helper reports the model damaged, the app hashes it again and downloads a good copy") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good))
        defer { fixture.cleanUp() }
        var damaged = good
        damaged[700] ^= 0xFF
        fixture.writeInstalledModel(damaged)
        fixture.helperRejectedModel()
        let controller = fixture.controller()
        controller.launch()
        await controller.waitUntilIdle()
        assertEqual(fixture.fetcher.requestCount, 1, "it downloads again")
        assertEqual(try? Data(contentsOf: fixture.store.modelURL), good, "the good copy is in place")
        assertEqual(controller.modelStatus, .ready)
    }

    await runSuite("When the helper reports the model damaged but the app's hash matches, nothing changes") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good))
        defer { fixture.cleanUp() }
        fixture.writeInstalledModel(good)
        fixture.helperRejectedModel()
        let controller = fixture.controller()
        controller.launch()
        controller.checkForAgentUse()
        await controller.waitUntilIdle()
        assertEqual(fixture.fetcher.requestCount, 0, "no download")
        assertEqual(try? Data(contentsOf: fixture.store.modelURL), good)
        assertTrue(FileManager.default.fileExists(atPath: fixture.paths.modelFailureURL.path), "the helper's file is left for the helper")
        assertEqual(controller.modelStatus, .ready)
    }

    await runSuite("Without the helper's report, the app doesn't re-hash or replace the model") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good))
        defer { fixture.cleanUp() }
        var damaged = good
        damaged[700] ^= 0xFF
        fixture.writeInstalledModel(damaged)
        let controller = fixture.controller()
        controller.launch()
        await controller.waitUntilIdle()
        assertEqual(fixture.fetcher.requestCount, 0)
        assertEqual(try? Data(contentsOf: fixture.store.modelURL), damaged, "the helper checks it before every start")
    }
    await runSuite("Enabling fails cleanly without downloading when program sync fails") { @MainActor in
        let fetcher = ControllerFetcher(body: good)
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: fetcher)
        defer { fixture.cleanUp() }
        let controller = AgentSearchModelController(
            store: fixture.store,
            defaults: fixture.defaults,
            isFeatureAvailable: true,
            agentIsInUse: { false },
            ensureProgramInstalled: { false },
            modelFailureMarker: fixture.paths.modelFailureURL,
            wantedMarkerURL: fixture.paths.wantedMarkerURL
        )
        controller.enable()
        await controller.waitUntilIdle()

        assertEqual(controller.modelStatus, .failed(.installationFailed))
        assertEqual(fetcher.requestCount, 0, "must not download 310 MB when llama-server sync fails")
    }

    await runSuite("Disabling Smarter search cleans up any stale wanted marker") { @MainActor in
        let fetcher = ControllerFetcher(body: good)
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: fetcher)
        defer { fixture.cleanUp() }
        try? FileManager.default.createDirectory(
            at: fixture.paths.wantedMarkerURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        FileManager.default.createFile(atPath: fixture.paths.wantedMarkerURL.path, contents: Data())
        fixture.writeInstalledModel(good)

        let controller = AgentSearchModelController(
            store: fixture.store,
            defaults: fixture.defaults,
            isFeatureAvailable: true,
            agentIsInUse: { false },
            ensureProgramInstalled: { true },
            modelFailureMarker: fixture.paths.modelFailureURL,
            wantedMarkerURL: fixture.paths.wantedMarkerURL
        )
        controller.disableAndRemoveModel()
        await controller.waitUntilIdle()

        assertFalse(controller.isEnabled)
        assertFalse(fixture.store.isInstalled)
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

    func useAgent() {
        try? FileManager.default.createDirectory(at: paths.mcpDirectory, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: paths.installedHelperURL.path, contents: Data("#!/bin/sh\n".utf8))
    }

    var bundledHelper: URL { root.appendingPathComponent("Bundle/Contents/Helpers/transcripted-mcp") }

    func writeInstalledModel(_ data: Data) {
        try? FileManager.default.createDirectory(at: paths.modelsDirectory, withIntermediateDirectories: true)
        try? data.write(to: store.modelURL)
    }

    func helperRejectedModel() {
        try? FileManager.default.createDirectory(
            at: paths.modelFailureURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        FileManager.default.createFile(atPath: paths.modelFailureURL.path, contents: Data("{}".utf8))
    }

    func supportTurnsOff() {
        defaults.set(false, forKey: AgentSearchPreferences.enabledKey)
    }

    func controller() -> AgentSearchModelController {
        let paths = self.paths
        let checks = useChecks
        let bundledHelper = self.bundledHelper
        let featureAvailable = self.featureAvailable
        return AgentSearchModelController(
            store: store,
            defaults: defaults,
            isFeatureAvailable: featureAvailable,
            agentIsInUse: {
                checks.count += 1
                return AgentSearchUsePolicy.agentIsInUse(
                    paths: paths, bundledHelperURL: bundledHelper, featureAvailable: featureAvailable
                )
            },
            modelFailureMarker: paths.modelFailureURL
        )
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: suite)
    }
}

private final class ControllerFetcher: PinnedModelFetching, @unchecked Sendable {
    private let body: Data
    private let lock = NSLock()
    private var requests = 0
    private var costlyAllowed: [Bool] = []
    private var stalled = false
    private let stallsFirstFetch: Bool
    private var currentStatus: Int
    private var costlyOnly: Bool

    init(body: Data, status: Int = 200, stallsFirstFetch: Bool = false, onlyCostlyNetwork: Bool = false) {
        self.body = body
        self.currentStatus = status
        self.stallsFirstFetch = stallsFirstFetch
        self.costlyOnly = onlyCostlyNetwork
    }

    var requestCount: Int { lock.withLock { requests } }
    var costlyNetworksAllowed: [Bool] { lock.withLock { costlyAllowed } }
    var onlyCostlyNetwork: Bool {
        get { lock.withLock { costlyOnly } }
        set { lock.withLock { costlyOnly = newValue } }
    }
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
        let allowsCostly = request.allowsExpensiveNetworkAccess && request.allowsConstrainedNetworkAccess
        let (shouldStall, status, refused): (Bool, Int, Bool) = lock.withLock {
            requests += 1
            costlyAllowed.append(allowsCostly)
            return (stallsFirstFetch && requests == 1, currentStatus, costlyOnly && !allowsCostly)
        }
        if refused {
            throw URLError(.notConnectedToInternet, userInfo: [
                NSURLErrorNetworkUnavailableReasonKey: URLError.NetworkUnavailableReason.expensive.rawValue,
            ])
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
