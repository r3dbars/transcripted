import Foundation

struct ParakeetAudioGraphOwnerToken: Equatable, Sendable {
    let generation: Int
    let engineIdentity: ObjectIdentifier

    init(generation: Int, engine: AnyObject) {
        self.generation = generation
        engineIdentity = ObjectIdentifier(engine)
    }

    func matches(generation: Int, engine: AnyObject) -> Bool {
        self.generation == generation && engineIdentity == ObjectIdentifier(engine)
    }

    func matchesEngine(_ engine: AnyObject) -> Bool {
        engineIdentity == ObjectIdentifier(engine)
    }
}

struct ParakeetAudioEngineQueueOwnerToken: Equatable, Sendable {
    let graphOwner: ParakeetAudioGraphOwnerToken
    let queueIdentity: ObjectIdentifier

    init(generation: Int, engine: AnyObject, queue: AnyObject) {
        graphOwner = ParakeetAudioGraphOwnerToken(generation: generation, engine: engine)
        queueIdentity = ObjectIdentifier(queue)
    }

    func matches(generation: Int, engine: AnyObject, queue: AnyObject) -> Bool {
        graphOwner.matches(generation: generation, engine: engine)
            && queueIdentity == ObjectIdentifier(queue)
    }

    func matchesResources(engine: AnyObject, queue: AnyObject) -> Bool {
        graphOwner.engineIdentity == ObjectIdentifier(engine)
            && queueIdentity == ObjectIdentifier(queue)
    }
}

/// Coalesces idle readiness probes on the same native graph/queue. A forced
/// graph replacement may proceed even if an old native stop never returns.
struct ParakeetPrewarmAdmissionState {
    private(set) var owner: ParakeetAudioEngineQueueOwnerToken?

    mutating func begin(owner: ParakeetAudioEngineQueueOwnerToken) -> Bool {
        guard self.owner?.graphOwner.engineIdentity != owner.graphOwner.engineIdentity
                || self.owner?.queueIdentity != owner.queueIdentity else { return false }
        self.owner = owner
        return true
    }

    mutating func transfer(from previous: ParakeetAudioEngineQueueOwnerToken, to next: ParakeetAudioEngineQueueOwnerToken) -> Bool {
        guard owner == previous else { return false }
        owner = next
        return true
    }

    mutating func finish(owner: ParakeetAudioEngineQueueOwnerToken) {
        if self.owner == owner { self.owner = nil }
    }
}

/// Owns the single admitted audio-start task. Finishing or cancelling an older
/// start cannot clear a successor that already owns a replacement graph.
struct ParakeetAudioStartAdmissionState: Equatable {
    private(set) var owner: ParakeetAudioEngineQueueOwnerToken?

    var isInProgress: Bool {
        owner != nil
    }

    mutating func begin(owner: ParakeetAudioEngineQueueOwnerToken) -> Bool {
        guard self.owner == nil else { return false }
        self.owner = owner
        return true
    }

    mutating func transfer(
        from previousOwner: ParakeetAudioEngineQueueOwnerToken,
        to nextOwner: ParakeetAudioEngineQueueOwnerToken
    ) -> Bool {
        guard owner == previousOwner else { return false }
        owner = nextOwner
        return true
    }

    @discardableResult
    mutating func finish(owner: ParakeetAudioEngineQueueOwnerToken) -> Bool {
        guard self.owner == owner else { return false }
        self.owner = nil
        return true
    }

    @discardableResult
    mutating func cancel() -> ParakeetAudioEngineQueueOwnerToken? {
        defer { owner = nil }
        return owner
    }
}

enum ParakeetTimedAudioEngineWorkPhase: String, Equatable, Sendable {
    case zombieReset
    case audioStart
    case deviceRecoverySnapshot
    case configurationTeardown
}

struct ParakeetTimedAudioEngineWorkLease: Equatable, Sendable {
    let owner: ParakeetAudioEngineQueueOwnerToken
    let phase: ParakeetTimedAudioEngineWorkPhase
}

/// Thread-safe ownership for one bounded audio-engine operation.
/// Completion clears only its exact lease; a newer MainActor owner can claim
/// still-pending work by engine+queue identity after advancing the generation.
final class ParakeetTimedAudioEngineWorkOwnership: @unchecked Sendable {
    private let lock = NSLock()
    private var pendingLease: ParakeetTimedAudioEngineWorkLease?

    func begin(
        owner: ParakeetAudioEngineQueueOwnerToken,
        phase: ParakeetTimedAudioEngineWorkPhase
    ) {
        lock.lock()
        pendingLease = ParakeetTimedAudioEngineWorkLease(owner: owner, phase: phase)
        lock.unlock()
    }

    @discardableResult
    func finish(
        owner: ParakeetAudioEngineQueueOwnerToken,
        phase: ParakeetTimedAudioEngineWorkPhase
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let lease = ParakeetTimedAudioEngineWorkLease(owner: owner, phase: phase)
        guard pendingLease == lease else { return false }
        pendingLease = nil
        return true
    }

    func isActive(
        owner: ParakeetAudioEngineQueueOwnerToken,
        phase: ParakeetTimedAudioEngineWorkPhase
    ) -> Bool {
        lock.withLock {
            pendingLease == ParakeetTimedAudioEngineWorkLease(owner: owner, phase: phase)
        }
    }

    func claimPendingWorkForSuccessor(
        currentEngine: AnyObject,
        currentQueue: AnyObject
    ) -> ParakeetTimedAudioEngineWorkLease? {
        lock.lock()
        defer { lock.unlock() }
        guard let pendingLease,
              pendingLease.owner.matchesResources(engine: currentEngine, queue: currentQueue) else {
            return nil
        }
        self.pendingLease = nil
        return pendingLease
    }
}

/// Bridges an audio start from cancellable worker work into a committed
/// recording. The tap may deliver only while the start is active or committed;
/// stop turns both queued work and any late callbacks into no-ops.
final class ParakeetAudioStartCancellationState: @unchecked Sendable {
    private enum State {
        case active
        case committed
        case cancelled
    }

    private let lock = NSLock()
    private var state: State = .active

    var canRunWork: Bool {
        lock.withLock { state == .active }
    }

    var canDeliverSamples: Bool {
        lock.withLock { state != .cancelled }
    }

    @discardableResult
    func commit() -> Bool {
        lock.withLock {
            guard state != .cancelled else { return false }
            state = .committed
            return true
        }
    }

    func cancel() {
        lock.withLock {
            state = .cancelled
        }
    }
}

enum ParakeetSystemInputWorkError: LocalizedError, Equatable {
    case timedOut(operation: String, timeoutMs: Int)
    case circuitOpen(operation: String, activeTimeouts: Int)

    var isTimedOut: Bool {
        if case .timedOut = self { return true }
        return false
    }

    var isCircuitOpen: Bool {
        if case .circuitOpen = self { return true }
        return false
    }

    var boundedWorkContext: [String: String] {
        switch self {
        case .timedOut(let operation, _):
            return WorkCircuitDiagnostics.properties(source: .systemInput, operation: operation)
        case .circuitOpen(let operation, let activeTimeouts):
            return WorkCircuitDiagnostics.properties(source: .systemInput, operation: operation, inflight: activeTimeouts)
        }
    }

    var errorDescription: String? {
        switch self {
        case .timedOut(let operation, let timeoutMs):
            return "System input \(operation) timed out after \(timeoutMs)ms"
        case .circuitOpen(let operation, let activeTimeouts):
            return "System input \(operation) skipped while \(activeTimeouts) timed-out operations are still running"
        }
    }
}

/// Serializes system-input work until an operation exceeds its budget. The
/// first timed-out queue may be replaced so one stuck HAL call does not deny
/// the next start. Two still-running timeouts open a hard circuit; later work
/// fails immediately instead of allocating more blocked queues and threads.
/// Work already executing may still finish, and callers reconcile that late
/// side effect through `cleanupAfterLateCompletion`.
final class ParakeetReplaceableSystemInputWorkCoordinator: @unchecked Sendable {
    /// Starts one operation's budget and calls `expire` when it runs out.
    /// Tests pass a timer they fire by hand, so "the work entered before its
    /// budget ran out" is a fact the test sets up, not a race with host load.
    typealias TimeoutScheduler = @Sendable (_ timeoutNanoseconds: UInt64, _ expire: @escaping @Sendable () -> Void) -> Void

    static let wallClockTimeouts: TimeoutScheduler = { timeoutNanoseconds, expire in
        DispatchQueue.global(qos: .userInitiated).asyncAfter(
            deadline: .now() + .nanoseconds(Int(timeoutNanoseconds)),
            execute: expire
        )
    }

    private static let maximumTimedOutWorkers = 2

    /// One scheduled operation's "who finished first" flags, shared by the
    /// work block and its timeout. `@unchecked Sendable`: both flags are only
    /// read or written under `lock`.
    private final class CompletionState: @unchecked Sendable {
        let lock = NSLock()
        var didComplete = false
        var didStart = false
    }

    /// The caller's closures, handed to the worker queue and the timeout.
    /// `@unchecked Sendable`: callers write them to run off the main actor,
    /// `work` and the late cleanup run only on the worker queue, and
    /// `completion` runs once, on whichever side claims `CompletionState`.
    private struct Callbacks<Value>: @unchecked Sendable {
        let value: Value

        init(_ value: Value) {
            self.value = value
        }
    }

    private let lock = NSLock()
    private let label: String
    private let scheduleTimeout: TimeoutScheduler
    private var queue: DispatchQueue
    private var generation: UInt64 = 0
    private var activeTimedOutWorkerCount = 0
    /// True when the current `queue` timed out while the hard circuit was full
    /// and could not be swapped immediately. Replaced lazily on the next
    /// admitted work once a stuck worker returns and closes the circuit, so
    /// recovery work never queues behind the remaining blocked worker.
    private var currentQueueHasTimedOutWork = false

    /// Called on the worker's queue right after a timed-out worker returns
    /// (late cleanup included) and gives back its circuit slot. Tests wait on
    /// it instead of guessing when the circuit has actually closed.
    private let timedOutWorkerReleased: (@Sendable () -> Void)?

    init(
        label: String,
        scheduleTimeout: @escaping TimeoutScheduler = wallClockTimeouts,
        timedOutWorkerReleased: (@Sendable () -> Void)? = nil
    ) {
        self.label = label
        self.scheduleTimeout = scheduleTimeout
        self.timedOutWorkerReleased = timedOutWorkerReleased
        queue = DispatchQueue(label: "\(label).0", qos: .utility)
    }

    /// The error `run` would fail with right now because the hard circuit is
    /// open, or nil while it admits work. It closes when a stuck call returns.
    func circuitOpenError(operation: String) -> ParakeetSystemInputWorkError? {
        let activeTimeouts = lock.withLock { activeTimedOutWorkerCount }
        guard activeTimeouts >= Self.maximumTimedOutWorkers else { return nil }
        return .circuitOpen(operation: operation, activeTimeouts: activeTimeouts)
    }

    func run<T>(
        operation: String,
        timeoutNanoseconds: UInt64,
        cleanupAfterLateCompletion: ((T) -> Void)? = nil,
        _ work: @escaping () -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            schedule(
                operation: operation,
                timeoutNanoseconds: timeoutNanoseconds,
                cleanupAfterLateCompletion: cleanupAfterLateCompletion,
                completion: { continuation.resume(with: $0) },
                work
            )
        }
    }

    func schedule<T>(
        operation: String,
        timeoutNanoseconds: UInt64,
        cleanupAfterLateCompletion: ((T) -> Void)? = nil,
        completion: @escaping (Result<T, Error>) -> Void,
        _ work: @escaping () -> T
    ) {
        let admission = lock.withLock { () -> (lease: (DispatchQueue, UInt64)?, activeTimeouts: Int) in
            guard activeTimedOutWorkerCount < Self.maximumTimedOutWorkers else {
                return (nil, activeTimedOutWorkerCount)
            }
            if currentQueueHasTimedOutWork {
                generation &+= 1
                queue = DispatchQueue(label: "\(label).\(generation)", qos: .utility)
                currentQueueHasTimedOutWork = false
            }
            return ((queue, generation), activeTimedOutWorkerCount)
        }
        guard let lease = admission.lease else {
            completion(
                .failure(
                    ParakeetSystemInputWorkError.circuitOpen(
                        operation: operation,
                        activeTimeouts: admission.activeTimeouts
                    )
                )
            )
            return
        }

        let completionState = CompletionState()
        let callbacks = Callbacks((
            work: work,
            completion: completion,
            cleanupAfterLateCompletion: cleanupAfterLateCompletion
        ))
        let timeoutMs = Int(timeoutNanoseconds / 1_000_000)

        lease.0.async { [self] in
            let (work, completion, cleanupAfterLateCompletion) = callbacks.value
            let shouldRun = completionState.lock.withLock {
                guard !completionState.didComplete else { return false }
                completionState.didStart = true
                return true
            }
            guard shouldRun else { return }

            let value = work()
            let completedBeforeTimeout = completionState.lock.withLock {
                guard !completionState.didComplete else { return false }
                completionState.didComplete = true
                return true
            }

            if completedBeforeTimeout {
                completion(.success(value))
            } else {
                // Late cleanup can block in native hardware teardown too.
                // Keep that worker inside the same hard circuit until all of
                // its native work, including cleanup, has actually returned.
                defer { timedOutWorkerCompleted() }
                cleanupAfterLateCompletion?(value)
            }
        }

        scheduleTimeout(timeoutNanoseconds) { [self] in
            let completion = callbacks.value.completion
            let timedOut = completionState.lock.withLock { () -> Bool in
                guard !completionState.didComplete else { return false }
                completionState.didComplete = true
                handleTimeout(
                    ifGeneration: lease.1,
                    workStarted: completionState.didStart
                )
                return true
            }
            guard timedOut else { return }

            completion(
                .failure(
                    ParakeetSystemInputWorkError.timedOut(
                        operation: operation,
                        timeoutMs: timeoutMs
                    )
                )
            )
        }
    }

    private func handleTimeout(
        ifGeneration expectedGeneration: UInt64,
        workStarted: Bool
    ) {
        lock.withLock {
            if workStarted {
                activeTimedOutWorkerCount += 1
            }
            guard generation == expectedGeneration else { return }
            guard activeTimedOutWorkerCount < Self.maximumTimedOutWorkers else {
                currentQueueHasTimedOutWork = true
                return
            }
            generation &+= 1
            queue = DispatchQueue(label: "\(label).\(generation)", qos: .utility)
            currentQueueHasTimedOutWork = false
        }
    }

    private func timedOutWorkerCompleted() {
        lock.withLock {
            activeTimedOutWorkerCount = max(0, activeTimedOutWorkerCount - 1)
        }
        timedOutWorkerReleased?()
    }
}

enum ParakeetZombieRecoveryOwnershipPolicy {
    static func canContinue(
        taskIsCancelled: Bool,
        recoveryIsCurrent: Bool,
        expectedOwner: ParakeetAudioGraphOwnerToken,
        currentGraphGeneration: Int,
        currentEngine: AnyObject
    ) -> Bool {
        !taskIsCancelled
            && recoveryIsCurrent
            && expectedOwner.matches(generation: currentGraphGeneration, engine: currentEngine)
    }
}

/// Copied stopped audio belongs to a recording, not to the AVAudioEngine that
/// captured it. Idle prewarm and route notifications may replace that graph
/// while a checkpoint conversion is in flight. A fresh recording or explicit
/// timeline mutation still revokes the copied samples.
struct ParakeetRecordedSamplesClaim: Equatable {
    let recordingIdentity: UUID
    let revision: UInt64

    func isCurrent(recordingIdentity: UUID, revision: UInt64, cancelled: Bool) -> Bool {
        !cancelled && recordingIdentity == self.recordingIdentity && revision == self.revision
    }
}

/// Finishing an old conversion/ASR task may release only its own admission.
/// A replacement recording can revoke that admission without waiting for the
/// old task, and its late completion cannot clear successor audio or busy UI.
struct ParakeetRecordedTranscriptionLease: Equatable {
    let identity: UUID
    let recordingIdentity: UUID
}

struct ParakeetRecordedTranscriptionOwnership {
    private(set) var activeLease: ParakeetRecordedTranscriptionLease?

    mutating func begin(recordingIdentity: UUID) -> ParakeetRecordedTranscriptionLease? {
        guard activeLease == nil else { return nil }
        let lease = ParakeetRecordedTranscriptionLease(identity: UUID(), recordingIdentity: recordingIdentity)
        activeLease = lease
        return lease
    }

    func owns(_ lease: ParakeetRecordedTranscriptionLease, recordingIdentity: UUID) -> Bool {
        activeLease == lease && lease.recordingIdentity == recordingIdentity
    }

    @discardableResult
    mutating func finish(_ lease: ParakeetRecordedTranscriptionLease, recordingIdentity: UUID) -> Bool {
        guard owns(lease, recordingIdentity: recordingIdentity) else { return false }
        activeLease = nil
        return true
    }

    mutating func revoke() {
        activeLease = nil
    }
}

/// One run at a time. A second caller joins the run already in flight instead
/// of starting its own, and the run counts as in progress until its work
/// returns. `ParakeetEngine.stopRecording` uses this so duplicate stops await
/// one tap removal and buffer drain, and config recovery can see a stop for
/// its whole lifetime (`audioStopInProgress`).
///
/// The first caller runs the work inline, on its own task, so a stop costs no
/// extra main-actor hop to start and none to resume the caller after the
/// work returns. That task's cancellation is visible to the work, so stop
/// work must never check cancellation (today it doesn't: the drain awaits a
/// detached task and checked continuations). Joiners wait on a continuation
/// and resume, in arrival order, right after the work returns.
@MainActor
final class ParakeetSingleFlightLifecycle {
    /// Non-nil while a run is in flight; holds the callers that joined it.
    private var waiters: [CheckedContinuation<Void, Never>]?

    var isInProgress: Bool {
        waiters != nil
    }

    func run(_ work: @MainActor () async -> Void) async {
        if waiters != nil {
            await withCheckedContinuation { continuation in
                if waiters == nil {
                    continuation.resume()
                } else {
                    waiters?.append(continuation)
                }
            }
            return
        }
        waiters = []
        await work()
        let joined = waiters ?? []
        waiters = nil
        for waiter in joined {
            waiter.resume()
        }
    }
}
