import Foundation

private final class FakeCleanupEngine: DictationSmartCleanupEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var warm: Bool
    private var stops = 0

    init(warm: Bool) { self.warm = warm }

    var isWarm: Bool { lock.withLock { warm } }
    var stopCount: Int { lock.withLock { stops } }
    func ensureWarm() async throws { lock.withLock { warm = true } }
    func prewarm(body: Data) async {}
    func complete(body: Data, timeout: TimeInterval) async throws -> DictationSmartCleanupCompletion {
        throw DictationSmartCleanupServerError.notRunning
    }
    func stop() async { lock.withLock { stops += 1; warm = false } }
    func stopNow() { lock.withLock { warm = false } }
    func reapOrphaned() async {}
}

@MainActor
func testDictationSmartCleanupMemoryPressure() async {
    let environment = DictationSmartCleanupService.Environment(
        isModelInstalled: { true },
        isCleanupEnabled: { true }
    )

    let idleEngine = FakeCleanupEngine(warm: false)
    let idle = DictationSmartCleanupService(engine: idleEngine, environment: environment)
    await idle.stopForMemoryPressure()
    runSuite("Low memory does nothing when no cleanup helper is running") {
        assertEqual(idleEngine.stopCount, 0)
    }

    let warmEngine = FakeCleanupEngine(warm: true)
    let warm = DictationSmartCleanupService(engine: warmEngine, environment: environment)
    await warm.stopForMemoryPressure()
    runSuite("Low memory stops a running cleanup helper") {
        assertEqual(warmEngine.stopCount, 1)
        assertFalse(warm.isServerWarm)
    }

    // A take is recording and the helper is due to load: it must not load.
    let pendingEngine = FakeCleanupEngine(warm: false)
    let pending = DictationSmartCleanupService(
        engine: pendingEngine,
        environment: environment,
        sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
    )
    pending.noteRecordingStarted(customDictionaryTerms: [])
    await pending.stopForMemoryPressure()
    runSuite("Low memory calls off a cleanup helper that is about to load") {
        assertEqual(pendingEngine.stopCount, 1)
        assertFalse(pending.isServerWarm)
    }
    pending.noteRecordingEnded()
}
