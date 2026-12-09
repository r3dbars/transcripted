import Foundation

/// Deterministic virtual clock for smart-cleanup service tests. Never reads
/// wall-clock time; every sleep resumes once when `advance(by:)` passes its
/// deadline or immediately on cancellation.
private final class SmartCleanupVirtualClock: @unchecked Sendable {
    private struct Waiter {
        let id: UInt64
        let wakeAt: TimeInterval
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var currentTime: TimeInterval = 1_000
    private var nextID: UInt64 = 1
    private var waiters: [Waiter] = []
    private var cancelledBeforeRegister = Set<UInt64>()
    private var countWaiters: [(threshold: Int, continuation: CheckedContinuation<Void, Never>)] = []

    var now: TimeInterval { lock.withLock { currentTime } }
    var waiterCount: Int { lock.withLock { waiters.count } }

    func sleep(_ duration: Duration) async throws {
        let parts = duration.components
        let seconds = TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
        let id: UInt64 = lock.withLock { defer { nextID &+= 1 }; return nextID }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let (cancelNow, readyCountWaiters): (Bool, [CheckedContinuation<Void, Never>]) = lock.withLock {
                    if Task.isCancelled || cancelledBeforeRegister.remove(id) != nil { return (true, []) }
                    waiters.append(Waiter(id: id, wakeAt: currentTime + max(0, seconds), continuation: continuation))
                    let count = waiters.count
                    var woken: [CheckedContinuation<Void, Never>] = []
                    countWaiters.removeAll { entry in
                        if count >= entry.threshold { woken.append(entry.continuation); return true }
                        return false
                    }
                    return (false, woken)
                }
                for woken in readyCountWaiters { woken.resume() }
                if cancelNow { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let removed: CheckedContinuation<Void, Error>? = lock.withLock {
                if let index = waiters.firstIndex(where: { $0.id == id }) {
                    return waiters.remove(at: index).continuation
                }
                cancelledBeforeRegister.insert(id)
                return nil
            }
            removed?.resume(throwing: CancellationError())
        }
    }

    func waitUntilWaiterCount(atLeast expected: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let readyNow: Bool = lock.withLock {
                if waiters.count >= expected { return true }
                countWaiters.append((threshold: expected, continuation: continuation))
                return false
            }
            if readyNow { continuation.resume() }
        }
    }

    func advance(by seconds: TimeInterval) async {
        let due: [CheckedContinuation<Void, Error>] = lock.withLock {
            currentTime += seconds
            var ready: [CheckedContinuation<Void, Error>] = []
            var remaining: [Waiter] = []
            for waiter in waiters {
                if waiter.wakeAt <= currentTime { ready.append(waiter.continuation) }
                else { remaining.append(waiter) }
            }
            waiters = remaining
            return ready
        }
        for continuation in due { continuation.resume() }
        for _ in 0..<10 { await Task.yield() }
    }
}

private final class MockSmartCleanupEngine: DictationSmartCleanupEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var warm = false
    private var ensureWarmCount = 0
    private var prewarmCount = 0
    private var completeCount = 0
    private var stopCount = 0
    private var completeGate: CheckedContinuation<Void, Error>?
    private var ensureWarmGate: CheckedContinuation<Void, Error>?

    var completeResult: Result<DictationSmartCleanupCompletion, Error> = .success(
        DictationSmartCleanupCompletion(content: "", predictedTokensPerSecond: 60.0, promptMs: 90.0)
    )
    var gateComplete = false
    var gateEnsureWarm = false
    var onCompleteEntered: (@Sendable () -> Void)?
    var onEnsureWarmEntered: (@Sendable () -> Void)?

    var isWarm: Bool {
        get { lock.withLock { warm } }
        set { lock.withLock { warm = newValue } }
    }
    var ensureWarmCalls: Int { lock.withLock { ensureWarmCount } }
    var prewarmCalls: Int { lock.withLock { prewarmCount } }
    var completeCalls: Int { lock.withLock { completeCount } }
    var stopCalls: Int { lock.withLock { stopCount } }

    func releaseEnsureWarmGate() {
        let continuation: CheckedContinuation<Void, Error>? = lock.withLock {
            gateEnsureWarm = false
            defer { ensureWarmGate = nil }
            return ensureWarmGate
        }
        continuation?.resume()
    }

    func ensureWarm() async throws {
        let (shouldGate, entered) = lock.withLock { () -> (Bool, (@Sendable () -> Void)?) in
            ensureWarmCount += 1
            return (gateEnsureWarm, onEnsureWarmEntered)
        }
        entered?()
        if shouldGate {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let resumeNow: Bool = lock.withLock {
                    if !gateEnsureWarm { return true }
                    ensureWarmGate = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }
        lock.withLock { warm = true }
    }
    func prewarm(body: Data) async { _ = body; lock.withLock { prewarmCount += 1 } }
    func stop() async { lock.withLock { stopCount += 1; warm = false } }
    func stopNow() { lock.withLock { stopCount += 1; warm = false } }
    func reapOrphaned() async {}

    func releaseCompleteGate() {
        let continuation: CheckedContinuation<Void, Error>? = lock.withLock {
            gateComplete = false
            defer { completeGate = nil }
            return completeGate
        }
        continuation?.resume()
    }

    func complete(body: Data, timeout: TimeInterval) async throws -> DictationSmartCleanupCompletion {
        _ = (body, timeout)
        let (shouldGate, entered) = lock.withLock { () -> (Bool, (@Sendable () -> Void)?) in
            completeCount += 1
            return (gateComplete, onCompleteEntered)
        }
        entered?()
        if shouldGate {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let resumeNow: Bool = lock.withLock {
                        if !gateComplete || Task.isCancelled { return true }
                        completeGate = continuation
                        return false
                    }
                    if resumeNow {
                        if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                        else { continuation.resume() }
                    }
                }
            } onCancel: {
                let pending: CheckedContinuation<Void, Error>? = lock.withLock {
                    defer { completeGate = nil }; return completeGate
                }
                pending?.resume(throwing: CancellationError())
            }
        }
        return try lock.withLock { completeResult }.get()
    }
}

private final class HangingSmartCleanupEngine: DictationSmartCleanupEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var warm = true
    private var cancelled = false
    private var continuation: CheckedContinuation<DictationSmartCleanupCompletion, Error>?

    var isWarm: Bool { lock.withLock { warm } }
    var wasCancelled: Bool { lock.withLock { cancelled } }

    func ensureWarm() async throws { lock.withLock { warm = true } }
    func prewarm(body: Data) async {}
    func stop() async { lock.withLock { warm = false } }
    func stopNow() { lock.withLock { warm = false } }
    func reapOrphaned() async {}

    func complete(body: Data, timeout: TimeInterval) async throws -> DictationSmartCleanupCompletion {
        _ = (body, timeout)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<DictationSmartCleanupCompletion, Error>) in
                let cancelNow: Bool = lock.withLock {
                    if cancelled || Task.isCancelled { cancelled = true; return true }
                    continuation = cont
                    return false
                }
                if cancelNow { cont.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let pending: CheckedContinuation<DictationSmartCleanupCompletion, Error>? = lock.withLock {
                cancelled = true
                defer { continuation = nil }
                return continuation
            }
            pending?.resume(throwing: CancellationError())
        }
    }
}

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0
    var value: Int { lock.withLock { storage } }
    func increment() { lock.withLock { storage += 1 } }
    func decrement() { lock.withLock { storage -= 1 } }
}

private final class AsyncLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        let toWake: [CheckedContinuation<Void, Never>] = lock.withLock {
            guard !fired else { return [] }
            fired = true
            defer { waiters.removeAll() }
            return waiters
        }
        for waiter in toWake { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready: Bool = lock.withLock {
                if fired { return true }
                waiters.append(continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }
}

@MainActor
func testDictationSmartCleanupService() async {
    let memory16GB: UInt64 = 16 * 1024 * 1024 * 1024
    let routedRunOn = "can we go through the settings page and check why the sidebar toggle keeps resetting after we restart the whole application every morning"
    let cleanedRunOn = "Can we go through the settings page and check why the sidebar toggle keeps resetting after we restart the whole application every morning?"

    func makeService(
        engine: any DictationSmartCleanupEngine,
        clock: SmartCleanupVirtualClock,
        modelInstalled: Bool = true,
        cleanupEnabled: Bool = true,
        memoryBytes: UInt64 = memory16GB
    ) -> DictationSmartCleanupService {
        DictationSmartCleanupService(
            engine: engine,
            environment: DictationSmartCleanupService.Environment(
                isModelInstalled: { modelInstalled },
                isCleanupEnabled: { cleanupEnabled },
                physicalMemoryBytes: { memoryBytes },
                thermalState: { .nominal },
                isLowPowerModeEnabled: { false }
            ),
            prewarmDelay: DictationSmartCleanupAdmission.prewarmDelaySeconds,
            sleep: { try await clock.sleep($0) },
            now: { clock.now }
        )
    }

    await runSuite("Short <4.5s recording cancels pre-warm and never starts server") {
        let clock = SmartCleanupVirtualClock()
        let engine = MockSmartCleanupEngine()
        let service = makeService(engine: engine, clock: clock)

        service.noteRecordingStarted(customDictionaryTerms: ["Transcripted"])
        await clock.waitUntilWaiterCount(atLeast: 1)
        await clock.advance(by: 2.0)
        service.noteRecordingEnded()
        await service.waitForPrewarmIfNeeded()

        assertEqual(engine.ensureWarmCalls, 0)
        assertEqual(engine.prewarmCalls, 0)
        assertFalse(service.isServerWarm)
    }

    await runSuite("Long >=4.5s recording starts server and fires pre-warm") {
        let clock = SmartCleanupVirtualClock()
        let engine = MockSmartCleanupEngine()
        let service = makeService(engine: engine, clock: clock)

        service.noteRecordingStarted(customDictionaryTerms: ["Transcripted"])
        await clock.waitUntilWaiterCount(atLeast: 1)
        await clock.advance(by: 4.5)
        await service.waitForPrewarmIfNeeded()

        assertEqual(engine.ensureWarmCalls, 1)
        assertEqual(engine.prewarmCalls, 1)
        assertTrue(service.isServerWarm)
        await service.stop()
    }

    await runSuite("Non-routed short take skips AI immediately even when server is warm") {
        let clock = SmartCleanupVirtualClock()
        let engine = MockSmartCleanupEngine()
        engine.isWarm = true
        let service = makeService(engine: engine, clock: clock)

        let shortInput = "Sounds good, thanks."
        let result = await service.refineIfNeeded(regexText: shortInput)

        assertEqual(result.text, shortInput)
        assertFalse(result.usedAIOutput)
        assertEqual(result.outcome, .skippedRouter)
        assertEqual(engine.completeCalls, 0)
        await service.stop()
    }

    await runSuite("Cold server on key-up skips immediately without cold-loading") {
        let clock = SmartCleanupVirtualClock()
        let engine = MockSmartCleanupEngine()
        let service = makeService(engine: engine, clock: clock)

        let result = await service.refineIfNeeded(regexText: routedRunOn)

        assertEqual(result.text, routedRunOn)
        assertFalse(result.usedAIOutput)
        assertEqual(result.outcome, .skippedAdmission)
        assertEqual(result.reason, DictationSmartCleanupAdmission.SkipReason.serverNotWarm.rawValue)
        assertEqual(engine.ensureWarmCalls, 0)
        assertEqual(engine.completeCalls, 0)
    }

    await runSuite("Valid AI response updates timing estimator and returns guarded text") {
        let clock = SmartCleanupVirtualClock()
        let engine = MockSmartCleanupEngine()
        engine.isWarm = true
        engine.completeResult = .success(
            DictationSmartCleanupCompletion(content: cleanedRunOn, predictedTokensPerSecond: 82.0, promptMs: 110.0)
        )
        let service = makeService(engine: engine, clock: clock)

        let result = await service.refineIfNeeded(regexText: routedRunOn)

        assertTrue(result.usedAIOutput)
        assertEqual(result.outcome, .applied)
        assertEqual(result.text, cleanedRunOn)
        assertEqual(service.currentTimingEstimator.sampleCount, 1)
        assertEqual(service.currentTimingEstimator.tokensPerSecond, 82.0)
        assertEqual(service.currentTimingEstimator.prefillMs, 110.0)
        await service.stop()
    }

    await runSuite("Predictive admission skips when estimated latency exceeds budget") {
        let clock = SmartCleanupVirtualClock()
        let engine = MockSmartCleanupEngine()
        engine.isWarm = true
        engine.completeResult = .success(
            DictationSmartCleanupCompletion(content: cleanedRunOn, predictedTokensPerSecond: 10.0, promptMs: 1400.0)
        )
        let service = makeService(engine: engine, clock: clock)

        let first = await service.refineIfNeeded(regexText: routedRunOn)
        assertTrue(first.usedAIOutput)
        assertEqual(engine.completeCalls, 1)

        let second = await service.refineIfNeeded(regexText: routedRunOn)
        assertEqual(second.text, routedRunOn)
        assertFalse(second.usedAIOutput)
        assertEqual(second.outcome, .skippedAdmission)
        assertEqual(second.reason, DictationSmartCleanupAdmission.SkipReason.predictedLatencyExceeded.rawValue)
        assertEqual(engine.completeCalls, 1)
        await service.stop()
    }

    await runSuite("Hung engine times out cleanly and falls back to regex text") {
        let clock = SmartCleanupVirtualClock()
        let engine = HangingSmartCleanupEngine()
        let service = makeService(engine: engine, clock: clock)

        let refineTask = Task { @MainActor in await service.refineIfNeeded(regexText: routedRunOn) }
        await clock.waitUntilWaiterCount(atLeast: 1)
        await clock.advance(by: 5.0)
        let result = await refineTask.value

        assertEqual(result.text, routedRunOn)
        assertFalse(result.usedAIOutput)
        assertEqual(result.outcome, .timedOut)
        assertTrue(engine.wasCancelled)
        await service.stop()
    }

    await runSuite("Failing engine falls back cleanly to regex text") {
        let clock = SmartCleanupVirtualClock()
        let engine = MockSmartCleanupEngine()
        engine.isWarm = true
        engine.completeResult = .failure(DictationSmartCleanupServerError.requestFailed)
        let service = makeService(engine: engine, clock: clock)

        let result = await service.refineIfNeeded(regexText: routedRunOn)

        assertEqual(result.text, routedRunOn)
        assertFalse(result.usedAIOutput)
        assertEqual(result.outcome, .engineError)
        await service.stop()
    }

    await runSuite("Refusal or excessive deletion from engine falls back to regex text") {
        let clock = SmartCleanupVirtualClock()
        let engine = MockSmartCleanupEngine()
        engine.isWarm = true
        let service = makeService(engine: engine, clock: clock)

        engine.completeResult = .success(
            DictationSmartCleanupCompletion(
                content: "I'm sorry, I cannot help with that request.",
                predictedTokensPerSecond: 70.0, promptMs: 80.0
            )
        )
        let refusal = await service.refineIfNeeded(regexText: routedRunOn)
        assertEqual(refusal.text, routedRunOn)
        assertFalse(refusal.usedAIOutput)
        assertEqual(refusal.outcome, .guardRejected)
        assertEqual(refusal.reason, DictationSmartCleanupMergeGuard.FallbackReason.refusalOrChatter.rawValue)

        engine.completeResult = .success(
            DictationSmartCleanupCompletion(content: "Check the settings page.", predictedTokensPerSecond: 70.0, promptMs: 80.0)
        )
        let deletion = await service.refineIfNeeded(regexText: routedRunOn)
        assertEqual(deletion.text, routedRunOn)
        assertFalse(deletion.usedAIOutput)
        assertEqual(deletion.outcome, .guardRejected)
        assertEqual(deletion.reason, DictationSmartCleanupMergeGuard.FallbackReason.excessiveDeletion.rawValue)
        await service.stop()
    }

    await runSuite("Idle TTL stops warm server after inactivity") {
        let clock = SmartCleanupVirtualClock()
        let engine = MockSmartCleanupEngine()
        let service = makeService(engine: engine, clock: clock, memoryBytes: memory16GB)

        service.noteRecordingStarted(customDictionaryTerms: [])
        await clock.waitUntilWaiterCount(atLeast: 1)
        await clock.advance(by: 4.5)
        await service.waitForPrewarmIfNeeded()
        assertTrue(service.isServerWarm)

        service.noteRecordingEnded()
        await clock.waitUntilWaiterCount(atLeast: 1)
        await clock.advance(by: 300.0)
        await service.waitForIdleTTLIfNeeded()

        assertEqual(engine.stopCalls, 1)
        assertFalse(service.isServerWarm)
    }

    await runSuite("Turning Smart Cleanup off during a take stops the warm helper when the take ends, without the idle wait") {
        let clock = SmartCleanupVirtualClock()
        let engine = MockSmartCleanupEngine()
        let enabled = AtomicCounter()
        enabled.increment()
        let service = DictationSmartCleanupService(
            engine: engine,
            environment: DictationSmartCleanupService.Environment(
                isModelInstalled: { true },
                isCleanupEnabled: { enabled.value > 0 },
                physicalMemoryBytes: { memory16GB },
                thermalState: { .nominal },
                isLowPowerModeEnabled: { false }
            ),
            prewarmDelay: DictationSmartCleanupAdmission.prewarmDelaySeconds,
            sleep: { try await clock.sleep($0) },
            now: { clock.now }
        )

        service.noteRecordingStarted(customDictionaryTerms: [])
        await clock.waitUntilWaiterCount(atLeast: 1)
        await clock.advance(by: 4.5)
        await service.waitForPrewarmIfNeeded()
        assertTrue(service.isServerWarm, "a long take warms the helper")

        enabled.decrement()
        // If anything waits on the clock from here, note how many stops had
        // happened by then and let the wait pass, so a regression fails
        // instead of hanging.
        let stopsWhenSomethingWaited = Task { @MainActor in
            await clock.waitUntilWaiterCount(atLeast: 1)
            let stops = engine.stopCalls
            await clock.advance(by: 900.0)
            return stops
        }
        service.noteRecordingEnded()
        await service.waitForIdleTTLIfNeeded()

        assertEqual(engine.stopCalls, 1, "the helper stops once the take ends")
        assertFalse(service.isServerWarm)
        // Nothing waited, so give the watcher a sleeper of its own to finish.
        let release = Task { try? await clock.sleep(.seconds(0)) }
        let stopsBeforeAnyWait = await stopsWhenSomethingWaited.value
        if stopsBeforeAnyWait == 0 {
            // The watcher already fired on an idle timeout; wake the release sleeper here.
            await clock.waitUntilWaiterCount(atLeast: 1)
            await clock.advance(by: 0)
        }
        await release.value
        assertEqual(stopsBeforeAnyWait, 1, "the helper stopped without waiting out an idle timeout")
    }

    await runSuite("stopIfIdle skips while refining and stops once idle") {
        let clock = SmartCleanupVirtualClock()
        let engine = MockSmartCleanupEngine()
        engine.isWarm = true
        engine.gateComplete = true
        engine.completeResult = .success(
            DictationSmartCleanupCompletion(content: cleanedRunOn, predictedTokensPerSecond: 75.0, promptMs: 95.0)
        )
        let enteredLatch = AsyncLatch()
        engine.onCompleteEntered = { enteredLatch.signal() }
        let service = makeService(engine: engine, clock: clock)

        let refineTask = Task { @MainActor in await service.refineIfNeeded(regexText: routedRunOn) }
        await enteredLatch.wait()

        assertTrue(service.isRefining)
        let stoppedWhileRefining = await service.stopIfIdle()
        assertFalse(stoppedWhileRefining, "stopIfIdle returns false while refining")
        assertEqual(engine.stopCalls, 0, "stopIfIdle must not kill server mid-refinement")
        assertTrue(service.isServerWarm)

        engine.releaseCompleteGate()
        let result = await refineTask.value
        assertTrue(result.usedAIOutput)
        assertFalse(service.isRefining)

        service.noteRecordingStarted(customDictionaryTerms: [])
        assertTrue(service.isRecording)
        let stoppedWhileRecording = await service.stopIfIdle()
        assertFalse(stoppedWhileRecording, "stopIfIdle returns false while recording")
        assertEqual(engine.stopCalls, 0, "stopIfIdle must not kill server while recording")
        service.noteRecordingEnded()
        assertFalse(service.isRecording)

        let stoppedOnceIdle = await service.stopIfIdle()
        assertTrue(stoppedOnceIdle, "stopIfIdle returns true once idle and stopped")
        assertEqual(engine.stopCalls, 1, "stopIfIdle stops server once idle")
        assertFalse(service.isServerWarm)
    }

    await runSuite("Short recording interrupting an in-flight ensureWarm still arms idle TTL") {
        let clock = SmartCleanupVirtualClock()
        let engine = MockSmartCleanupEngine()
        engine.gateEnsureWarm = true
        let bootEntered = AsyncLatch()
        engine.onEnsureWarmEntered = { bootEntered.signal() }
        let service = makeService(engine: engine, clock: clock, memoryBytes: memory16GB)

        // Recording 1 passes 4.5s and starts booting the server, then ends while boot is in flight.
        service.noteRecordingStarted(customDictionaryTerms: ["Transcripted"])
        await clock.waitUntilWaiterCount(atLeast: 1)
        await clock.advance(by: 4.5)
        await bootEntered.wait()
        service.noteRecordingEnded()
        assertFalse(service.isServerWarm, "server is still booting when recording 1 ends")

        // Short recording 2 starts and ends in 1.0s while recording 1's ensureWarm() is still running.
        service.noteRecordingStarted(customDictionaryTerms: [])
        await clock.waitUntilWaiterCount(atLeast: 1)
        await clock.advance(by: 1.0)
        service.noteRecordingEnded()

        // Now recording 1's ensureWarm() completes. Idle TTL MUST be armed so the 3.5 GB helper isn't orphaned.
        engine.releaseEnsureWarmGate()
        await service.waitForPrewarmIfNeeded()
        assertTrue(service.isServerWarm, "server finished warming")
        await clock.waitUntilWaiterCount(atLeast: 1)
        await clock.advance(by: 300.0)
        await service.waitForIdleTTLIfNeeded()

        assertEqual(engine.stopCalls, 1, "idle TTL stopped server after interrupted prewarm finished")
        assertFalse(service.isServerWarm, "no orphaned warm server")
    }

    await runSuite("Idle TTL does not arm while recording is still active, and beforeServerStart runs before ensureWarm") {
        let clock = SmartCleanupVirtualClock()
        let engine = MockSmartCleanupEngine()
        let service = makeService(engine: engine, clock: clock, memoryBytes: memory16GB)
        var hookOrder: [String] = []
        service.beforeServerStart = {
            hookOrder.append("beforeServerStart")
        }
        engine.onEnsureWarmEntered = {
            // Observe on main-safe lock via ensureWarmCalls already incremented
        }

        service.noteRecordingStarted(customDictionaryTerms: [])
        await clock.waitUntilWaiterCount(atLeast: 1)
        await clock.advance(by: 4.5)
        await service.waitForPrewarmIfNeeded()

        assertEqual(hookOrder, ["beforeServerStart"], "beforeServerStart hook fired before booting server")
        assertTrue(service.isServerWarm)
        assertEqual(clock.waiterCount, 0, "idle TTL must NOT be armed while still recording")

        // Advance well past 300s while recording is still active
        await clock.advance(by: 400.0)
        assertEqual(engine.stopCalls, 0, "long recording keeps server warm until recording ends")

        // Ending recording arms the idle TTL
        service.noteRecordingEnded()
        await clock.waitUntilWaiterCount(atLeast: 1)
        await clock.advance(by: 300.0)
        await service.waitForIdleTTLIfNeeded()
        assertEqual(engine.stopCalls, 1, "idle TTL stops server 300s after recording ends")
    }

    await runSuite("Cold server refineIfNeeded short-circuits before checking model installation") {
        let clock = SmartCleanupVirtualClock()
        let engine = MockSmartCleanupEngine()
        let installChecks = AtomicCounter()
        let service = DictationSmartCleanupService(
            engine: engine,
            environment: DictationSmartCleanupService.Environment(
                isModelInstalled: {
                    installChecks.increment()
                    return true
                },
                isCleanupEnabled: { true },
                physicalMemoryBytes: { memory16GB },
                thermalState: { .nominal },
                isLowPowerModeEnabled: { false }
            ),
            prewarmDelay: DictationSmartCleanupAdmission.prewarmDelaySeconds,
            sleep: { try await clock.sleep($0) },
            now: { clock.now }
        )

        let result = await service.refineIfNeeded(regexText: routedRunOn)
        assertEqual(result.outcome, .skippedAdmission)
        assertEqual(result.reason, DictationSmartCleanupAdmission.SkipReason.serverNotWarm.rawValue)
        assertEqual(installChecks.value, 0, "cold server never touches disk via isModelInstalled")
    }

    runSuite("Generation-scoped ProcessSlotState prevents stale stopProcessOnly from clobbering newer generation") {
        var slot = DictationSmartCleanupLlamaServer.ProcessSlotState()
        let staleChild = Process()
        let freshChild = Process()

        let gen1 = slot.beginGeneration()
        assertTrue(slot.install(process: staleChild, apiKey: "key-1", port: 17_900, expectedGeneration: gen1))

        // Stop advances generation, then generation 2 installs a fresh process
        _ = slot.detachForStop()
        let gen2 = slot.beginGeneration()
        assertTrue(slot.install(process: freshChild, apiKey: "key-2", port: 17_901, expectedGeneration: gen2))

        // Stale gen1 failure cleanup runs stopProcessOnly(expectedGeneration: gen1, failedChild: staleChild)
        let toShutDownStale = slot.detachProcessOnly(expectedGeneration: gen1, failedChild: staleChild)
        assertTrue(toShutDownStale === staleChild, "failed stale child is still returned for local shutdown")
        assertTrue(slot.process === freshChild, "newer generation process is untouched")
        assertEqual(slot.apiKey, "key-2", "newer generation API key is untouched")
        assertEqual(slot.port, 17_901, "newer generation port is untouched")

        // Stale gen1 with no failedChild returns nil and leaves gen2 untouched
        let toShutDownNil = slot.detachProcessOnly(expectedGeneration: gen1, failedChild: nil)
        assertNil(toShutDownNil, "stale generation without failedChild shuts down nothing")
        assertTrue(slot.process === freshChild, "newer generation still intact")

        // Matching gen2 with mismatched child leaves gen2 untouched and returns mismatched child
        let wrongChild = slot.detachProcessOnly(expectedGeneration: gen2, failedChild: staleChild)
        assertTrue(wrongChild === staleChild)
        assertTrue(slot.process === freshChild)

        // Matching gen2 with matching child clears state and returns freshChild
        let cleared = slot.detachProcessOnly(expectedGeneration: gen2, failedChild: freshChild)
        assertTrue(cleared === freshChild)
        assertNil(slot.process)
        assertNil(slot.apiKey)
        assertNil(slot.port)
        assertFalse(slot.isHealthy)
    }

    runSuite("Shared PinnedModelStore singleton is reused across Meeting Titles and Smart Dictation Cleanup") {
        assertTrue(
            PinnedModelStore.sharedMeetingTitles === MeetingTitlesModelStore.sharedMeetingTitles,
            "sharedMeetingTitles returns the exact same PinnedModelStore instance"
        )
    }

    runSuite("Server launch arguments and completion parser match dictation spec") {
        let args = DictationSmartCleanupLlamaServer.launchArguments(port: 17_900, cacheRAMMiB: 512)
        assertEqual(args, [
            "-m", "/dev/fd/0", "--host", "127.0.0.1", "--port", "17900",
            "-c", "2048", "-np", "1", "-ngl", "99", "-fa", "on", "--jinja",
            "--no-webui", "--poll", "0", "--cache-reuse", "256", "--cache-ram", "512",
            "--spec-type", "ngram-simple", "--spec-ngram-simple-size-n", "3", "--spec-draft-n-max", "32",
        ])

        let json = #"{"choices":[{"message":{"content":"Fixed text."}}],"timings":{"predicted_per_second":68.5,"prompt_ms":104.2}}"#
        let parsed = try? DictationSmartCleanupLlamaServer.parseCompletion(from: Data(json.utf8))
        assertEqual(parsed, DictationSmartCleanupCompletion(content: "Fixed text.", predictedTokensPerSecond: 68.5, promptMs: 104.2))
    }
}
