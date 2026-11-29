import CryptoKit
import Foundation

func testPinnedModelStore() async {
    let good = Data("GGUF".utf8) + Data((0..<6_140).map { UInt8($0 % 227) })
    let goodHash = SHA256.hash(data: good).map { String(format: "%02x", $0) }.joined()
    let asset = PinnedModelAsset(
        identifier: "tiny-shared", repository: "example/tiny", revision: "aaa111",
        fileName: "tiny-shared.gguf", expectedBytes: Int64(good.count), sha256: goodHash
    )

    await runSuite("Two app copies downloading the same model take turns, and the second finds it installed") {
        let root = temporaryModelsRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let firstFetcher = HeldFetcher(body: good, holds: true)
        let secondFetcher = HeldFetcher(body: good, holds: false)
        let waits = WaitLog()
        let first = store(asset: asset, root: root, fetcher: firstFetcher, waits: WaitLog())
        let second = store(asset: asset, root: root, fetcher: secondFetcher, waits: waits)

        let firstDownload = Task { try await first.download { _, _ in } }
        while !firstFetcher.isHolding { try? await Task.sleep(for: .milliseconds(2)) }
        let secondDownload = Task { try await second.download { _, _ in } }
        // Also stops if it fetched anyway, so a broken lock fails instead of hanging.
        while waits.count == 0, secondFetcher.requestCount == 0 { try? await Task.sleep(for: .milliseconds(2)) }
        assertEqual(secondFetcher.requestCount, 0, "the second copy waits instead of writing the same partial")

        firstFetcher.release()
        let firstResult: Void? = try? await firstDownload.value
        let secondResult: Void? = try? await secondDownload.value
        assertNotNil(firstResult, "the first download finishes")
        assertNotNil(secondResult, "the second one finishes too")
        assertEqual(secondFetcher.requestCount, 0, "it found the model installed")
        assertEqual(try? second.openVerifiedModel().readToEnd(), good, "the installed model is whole")
    }

    await runSuite("A download waits while another process holds the model's lock, then goes ahead") {
        let root = temporaryModelsRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fetcher = HeldFetcher(body: good, holds: false)
        let waits = WaitLog()
        let store = store(asset: asset, root: root, fetcher: fetcher, waits: waits)
        try? FileManager.default.createDirectory(at: store.modelDirectory, withIntermediateDirectories: true)
        // Another process: its own open file and lock.
        let other = open(store.downloadLockURL.path, O_RDWR | O_CREAT, 0o600)
        assertEqual(flock(other, LOCK_EX | LOCK_NB), 0)

        let download = Task { try await store.download { _, _ in } }
        while waits.count == 0, fetcher.requestCount == 0 { try? await Task.sleep(for: .milliseconds(2)) }
        assertEqual(fetcher.requestCount, 0, "nothing is fetched while the other process holds the lock")
        assertFalse(store.isInstalled)

        close(other)
        let result: Void? = try? await download.value
        assertNotNil(result)
        assertEqual(fetcher.requestCount, 1)
        assertTrue(store.isInstalled)
    }

    await runSuite("Cancelling a download that waits for another process stops it without touching the other's files") {
        let root = temporaryModelsRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fetcher = HeldFetcher(body: good, holds: false)
        let waits = WaitLog()
        let store = store(asset: asset, root: root, fetcher: fetcher, waits: waits)
        try? FileManager.default.createDirectory(at: store.modelDirectory, withIntermediateDirectories: true)
        try? good.prefix(2_000).write(to: store.partialURL)
        let other = open(store.downloadLockURL.path, O_RDWR | O_CREAT, 0o600)
        defer { close(other) }
        assertEqual(flock(other, LOCK_EX | LOCK_NB), 0)

        let download = Task { try await store.download { _, _ in } }
        while waits.count == 0, fetcher.requestCount == 0 { try? await Task.sleep(for: .milliseconds(2)) }
        download.cancel()
        let outcome = await download.result
        if case .success = outcome { assertTrue(false, "a cancelled wait doesn't report success") }
        assertEqual(fetcher.requestCount, 0)
        assertEqual(store.partialBytes, 2_000, "the other process's partial is left as it was")
    }

    runSuite("Partial downloads are named for their pin; the current meeting titles pin keeps its old name") {
        let root = temporaryModelsRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let pinned = store(asset: asset, root: root, fetcher: HeldFetcher(body: good, holds: false), waits: WaitLog())
        assertEqual(pinned.partialURL.lastPathComponent, "tiny-shared.gguf.\(goodHash.prefix(12)).partial")

        let titlesPin = MeetingTitlesModelAsset(
            identifier: "gemma-4-e2b-it-q4km", repository: "example/titles", revision: "bbb222",
            fileName: "titles.gguf", expectedBytes: 3_106_738_272,
            sha256: MeetingTitlesModelStore.meetingTitlesUnnamedPartialSHA256
        )
        let titles = MeetingTitlesModelStore(asset: titlesPin, rootDirectory: root, fetcher: HeldFetcher(body: good, holds: false))
        try? FileManager.default.createDirectory(at: titles.modelDirectory, withIntermediateDirectories: true)
        try? Data(repeating: 9, count: 1_000).write(to: titles.modelDirectory.appendingPathComponent("model.gguf.partial"))
        assertEqual(titles.partialBytes, 1_000, "a half-finished titles download from before still resumes")

        let laterTitles = MeetingTitlesModelStore(asset: asset, rootDirectory: root, fetcher: HeldFetcher(body: good, holds: false))
        assertEqual(laterTitles.partialURL.lastPathComponent, "model.gguf.\(goodHash.prefix(12)).partial", "a later titles pin gets its own name")
    }
}

private func temporaryModelsRoot() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("pinned-model-store-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func store(asset: PinnedModelAsset, root: URL, fetcher: HeldFetcher, waits: WaitLog) -> PinnedModelStore {
    PinnedModelStore(
        asset: asset,
        rootDirectory: root,
        modelDirectory: root,
        modelFileName: asset.fileName,
        fetcher: fetcher,
        availableDiskSpace: { _ in nil },
        retryDelays: [],
        waitForOtherDownload: {
            waits.note()
            try await Task.sleep(for: .milliseconds(5))
        }
    )
}

/// Counts the waits for another process's download.
private final class WaitLog: @unchecked Sendable {
    private let lock = NSLock()
    private var waits = 0
    var count: Int { lock.withLock { waits } }
    func note() { lock.withLock { waits += 1 } }
}

/// Serves `body`. With `holds`, it sends half, then waits for `release()`
/// before sending the rest, like a slow connection.
private final class HeldFetcher: PinnedModelFetching, @unchecked Sendable {
    private let body: Data
    private let holds: Bool
    private let lock = NSLock()
    private var requests = 0
    private var holding = false
    private var released = false

    init(body: Data, holds: Bool) {
        self.body = body
        self.holds = holds
    }

    var requestCount: Int { lock.withLock { requests } }
    var isHolding: Bool { lock.withLock { holding } }
    func release() { lock.withLock { released = true } }

    func fetch(
        _ request: URLRequest,
        onResponse: @escaping @Sendable (Int, [String: String]) throws -> Void,
        onData: @escaping @Sendable (Data) throws -> Void
    ) async throws {
        lock.withLock { requests += 1 }
        try onResponse(200, [:])
        guard holds else {
            try onData(body)
            return
        }
        let half = body.count / 2
        try onData(body.prefix(half))
        lock.withLock { holding = true }
        while !lock.withLock({ released }) {
            try await Task.sleep(for: .milliseconds(2))
        }
        try onData(body.suffix(from: half))
    }
}
