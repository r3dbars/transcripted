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

    await runSuite("With the feature switched off, nothing downloads, the marker is never checked and no row shows") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good), featureAvailable: false)
        defer { fixture.cleanUp() }
        fixture.useAgent()
        fixture.helperRejectedModel()
        let controller = fixture.controller()
        controller.launch()
        controller.checkForAgentUse()
        controller.retry()
        await controller.waitUntilIdle()
        assertEqual(fixture.fetcher.requestCount, 0, "no download")
        assertEqual(fixture.useChecks.count, 0, "no use or marker check")
        assertFalse(controller.modelIsInUse)
        assertFalse(fixture.showsRow(controller))
    }

    await runSuite("Someone who never connects an agent never downloads the model and sees no row") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good))
        defer { fixture.cleanUp() }
        let controller = fixture.controller()
        controller.launch()
        controller.checkForAgentUse()
        await controller.waitUntilIdle()
        assertEqual(fixture.fetcher.requestCount, 0)
        assertEqual(controller.modelStatus, .notDownloaded)
        assertFalse(fixture.showsRow(controller))
    }

    await runSuite("At launch, with an agent in use, the model downloads by itself, off costly networks, and the row says it's on") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good))
        defer { fixture.cleanUp() }
        fixture.useAgent()
        let controller = fixture.controller()
        controller.launch()
        await controller.waitUntilIdle()
        assertEqual(controller.modelStatus, .ready)
        assertTrue(FileManager.default.fileExists(atPath: fixture.paths.modelsDirectory.appendingPathComponent("tiny-search.gguf").path))
        assertEqual(fixture.fetcher.costlyNetworksAllowed, [false], "the automatic download skips hotspots and Low Data Mode")
        assertTrue(fixture.showsRow(controller))
        assertTrue(controller.modelIsInUse)
    }

    await runSuite("Opening Settings or connecting an agent starts the download") {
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

    await runSuite("The support-only setting, turned off, stops a download and removes what's on disk at the next check") {
        let fetcher = ControllerFetcher(body: good, stallsFirstFetch: true)
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: fetcher)
        defer { fixture.cleanUp() }
        fixture.useAgent()
        let controller = fixture.controller()
        controller.launch()
        while !fetcher.hasStalled { try? await Task.sleep(for: .milliseconds(2)) }
        assertTrue(fixture.store.partialBytes > 0, "part of the model arrived")
        fixture.supportTurnsOff()
        controller.checkForAgentUse()
        await controller.waitUntilIdle()
        assertEqual(controller.modelStatus, .notDownloaded)
        assertFalse(FileManager.default.fileExists(atPath: fixture.paths.modelsDirectory.path), "the partial is gone")
        assertFalse(controller.modelIsInUse)
        assertFalse(fixture.showsRow(controller), "nothing in the UI mentions it")
        assertEqual(fetcher.requestCount, 1)
    }

    await runSuite("The support-only setting, off at launch, removes a downloaded model, and deleting it downloads again") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good))
        defer { fixture.cleanUp() }
        fixture.useAgent()
        let first = fixture.controller()
        first.launch()
        await first.waitUntilIdle()
        assertTrue(fixture.store.isInstalled)

        fixture.supportTurnsOff()
        let relaunched = fixture.controller()
        relaunched.launch()
        await relaunched.waitUntilIdle()
        assertFalse(fixture.store.isInstalled, "the model is removed")
        relaunched.retry()
        relaunched.checkForAgentUse()
        await relaunched.waitUntilIdle()
        assertEqual(fixture.fetcher.requestCount, 1, "nothing downloads while it's off")

        fixture.defaults.removeObject(forKey: AgentSearchPreferences.enabledKey)
        relaunched.checkForAgentUse()
        await relaunched.waitUntilIdle()
        assertTrue(fixture.store.isInstalled)
        assertEqual(fixture.fetcher.requestCount, 2)
    }

    await runSuite("An agent pointed by hand at a helper the app never installed gets the program, then the model") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good))
        defer { fixture.cleanUp() }
        fixture.writeBundledProgram()
        fixture.helperAskedForModel()
        let controller = fixture.controller()
        controller.launch()
        await controller.waitUntilIdle()
        assertTrue(AgentSearchProgramSync.helperCanRun(fixture.paths.programURL), "the program is where the helper runs it")
        assertEqual(fixture.fetcher.requestCount, 1)
        assertEqual(controller.modelStatus, .ready)
    }

    await runSuite("A helper's request never downloads a model when this build has no program to go with it") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good))
        defer { fixture.cleanUp() }
        fixture.helperAskedForModel()
        let controller = fixture.controller()
        controller.launch()
        controller.checkForAgentUse()
        await controller.waitUntilIdle()
        assertEqual(fixture.fetcher.requestCount, 0, "a model the helper could never run isn't downloaded")
        assertEqual(controller.modelStatus, .notDownloaded)
        assertFalse(controller.agentInUse)
    }

    await runSuite("Free up space removes the model when no agent uses it") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good))
        defer { fixture.cleanUp() }
        fixture.writeInstalledModel(good)
        let controller = fixture.controller()
        controller.launch()
        await controller.waitUntilIdle()
        assertFalse(controller.modelIsInUse)
        let result = try? await controller.removeModelWhileOff()
        assertEqual(result?.removedBytes, Int64(good.count))
        assertFalse(fixture.store.isInstalled)
        assertEqual(fixture.fetcher.requestCount, 0, "it doesn't come back without an agent")
    }

    await runSuite("Free up space keeps the model when an agent was connected after the click") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good))
        defer { fixture.cleanUp() }
        fixture.writeInstalledModel(good)
        let controller = fixture.controller()
        controller.launch()
        await controller.waitUntilIdle()
        // Free up space is clicked here, with no agent in use...
        assertFalse(controller.modelIsInUse)
        // ...and an agent is connected before its removal starts.
        fixture.useAgent()
        let result = try? await controller.removeModelWhileOff()
        assertEqual(result, .empty, "nothing is removed")
        assertTrue(fixture.store.isInstalled)
        assertTrue(controller.modelIsInUse)
    }

    await runSuite("Free up space removes an old download in a build without the feature") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good), featureAvailable: false)
        defer { fixture.cleanUp() }
        fixture.useAgent()
        fixture.writeInstalledModel(good)
        let controller = fixture.controller()
        let result = try? await controller.removeModelWhileOff()
        assertEqual(result?.removedBytes, Int64(good.count))
        assertFalse(FileManager.default.fileExists(atPath: fixture.store.modelURL.path))
        assertEqual(fixture.fetcher.requestCount, 0)
    }

    await runSuite("Free up space leaves the model alone while an agent uses it") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good))
        defer { fixture.cleanUp() }
        fixture.useAgent()
        let controller = fixture.controller()
        controller.launch()
        await controller.waitUntilIdle()
        let result = try? await controller.removeModelWhileOff()
        assertEqual(result, .empty)
        assertTrue(fixture.store.isInstalled)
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
        assertTrue(fixture.showsRow(controller), "the row shows the failure")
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
        second.useAgent()
        let failing = second.controller()
        failing.launch()
        await failing.waitUntilIdle()
        relaunchFetcher.status = 200
        failing.launch()
        await failing.waitUntilIdle()
        assertEqual(failing.modelStatus, .ready, "the next launch tries again")
    }

    await runSuite("On a hotspot or Low Data Mode the download waits quietly and goes at the next Settings open") {
        let fetcher = ControllerFetcher(body: good, onlyCostlyNetwork: true)
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: fetcher)
        defer { fixture.cleanUp() }
        fixture.useAgent()
        let controller = fixture.controller()
        controller.launch()
        await controller.waitUntilIdle()
        assertEqual(controller.modelStatus, .waitingForNetwork, "waiting, not failed")
        assertTrue(fixture.showsRow(controller))
        controller.checkForAgentUse()
        await controller.waitUntilIdle()
        assertEqual(controller.modelStatus, .waitingForNetwork, "still only a hotspot")
        assertEqual(fetcher.requestCount, 2, "each Settings open tries again")

        fetcher.onlyCostlyNetwork = false
        controller.checkForAgentUse()
        await controller.waitUntilIdle()
        assertEqual(controller.modelStatus, .ready)
        assertEqual(fetcher.costlyNetworksAllowed, [false, false, false], "every automatic try stays off costly networks")
    }

    await runSuite("When the helper reports the model damaged, the app hashes it again and downloads a good copy") {
        let fixture = ControllerFixture(asset: tinyAsset, fetcher: ControllerFetcher(body: good))
        defer { fixture.cleanUp() }
        fixture.useAgent()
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
        fixture.useAgent()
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
        fixture.useAgent()
        var damaged = good
        damaged[700] ^= 0xFF
        fixture.writeInstalledModel(damaged)
        let controller = fixture.controller()
        controller.launch()
        await controller.waitUntilIdle()
        assertEqual(fixture.fetcher.requestCount, 0)
        assertEqual(try? Data(contentsOf: fixture.store.modelURL), damaged, "the helper checks it before every start")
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

    /// A helper the app didn't install searched without the model.
    func helperAskedForModel() {
        try? FileManager.default.createDirectory(
            at: paths.wantedMarkerURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        FileManager.default.createFile(atPath: paths.wantedMarkerURL.path, contents: Data())
    }

    /// A fake app bundle's helper folder: the helper's URL, with or without
    /// the program next to it (`writeBundledProgram`).
    var bundledHelper: URL { root.appendingPathComponent("Bundle/Contents/Helpers/transcripted-mcp") }

    func writeBundledProgram() {
        let program = AgentSearchProgramSync.bundledProgramURL(besideBundledHelper: bundledHelper)
        try? FileManager.default.createDirectory(at: program.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? "#!/bin/sh\n".write(to: program, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: program.path)
    }

    /// A model file already on disk (from an earlier download).
    func writeInstalledModel(_ data: Data) {
        try? FileManager.default.createDirectory(at: paths.modelsDirectory, withIntermediateDirectories: true)
        try? data.write(to: store.modelURL)
    }

    /// The helper's hash check failed on the model on disk.
    func helperRejectedModel() {
        try? FileManager.default.createDirectory(
            at: paths.modelFailureURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        FileManager.default.createFile(atPath: paths.modelFailureURL.path, contents: Data("{}".utf8))
    }

    /// What `defaults write ... agentSearchModelEnabled -bool false` does.
    func supportTurnsOff() {
        defaults.set(false, forKey: AgentSearchPreferences.enabledKey)
    }

    func showsRow(_ controller: AgentSearchModelController) -> Bool {
        AgentSearchSettingsCopy.showsRow(
            featureAvailable: controller.isFeatureAvailable,
            isEnabled: controller.isEnabled,
            status: controller.modelStatus,
            agentInUse: controller.agentInUse
        )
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

/// Serves `body` with `status`. With `stallsFirstFetch`, the first fetch
/// writes half the body and then waits until it is cancelled, like a slow
/// connection. With `onlyCostlyNetwork`, the only network is a hotspot, and a
/// request that refuses expensive networks fails the way URLSession fails it.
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
    /// Per request: whether it allowed expensive and constrained networks.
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
