import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

/// One meeting at a time, just-saved meetings ahead of the backfill.
///
/// Never starts a job while `isBusy` (a meeting recording, a dictation, or a
/// meeting being transcribed). The app calls `noteBusyStarted` the moment one
/// of those starts, so a running job is cancelled then and there (a poll is
/// only the backstop), the helper stops and the meeting goes back to the
/// front. The helper (about 3.5 GB) starts again only after `quietPeriod`
/// with nothing busy, so a burst of dictations doesn't load and kill it each
/// time. A meeting whose speaker review still waits for answers is held and
/// tried again later. A meeting whose transcript changed while the model
/// read it goes back to the front (at most `transcriptChangedRetries` times
/// in a row) with its title evidence. The rescan's jobs (`waitsForPower`) stay queued while
/// `holdsCatchUp` (on battery); anything else queued goes ahead of them.
/// Turning the feature off cancels everything for good. The engine stops
/// whenever the queue runs dry.
@MainActor
final class MeetingTitlesQueue {
    struct Environment {
        var isEnabled: @MainActor () -> Bool
        var isBusy: @MainActor () -> Bool
        /// True while this meeting (file, capture id) has a speaker review
        /// waiting for answers.
        var isAwaitingSpeakerReview: @MainActor (URL, UUID?) -> Bool = { _, _ in false }
        var sleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
        /// Monotonic seconds. Tests pass a virtual clock that `sleep` moves.
        var now: @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        var busyPollInterval: Duration = .seconds(5)
        /// How often a running job checks whether the app got busy, behind
        /// the start signal.
        var runningPollInterval: Duration = .seconds(1)
        /// How long nothing may be busy before the helper starts again.
        var quietPeriod: Duration = .seconds(45)
        /// How often meetings held for a speaker review are looked at again.
        var reviewPollInterval: Duration = .seconds(30)
        /// True while the rescan of saved meetings should wait (the Mac is
        /// on battery, busy with user input, thermally throttled, or in Low
        /// Power Mode). Only asked while such a job is queued.
        var holdsCatchUp: @MainActor () -> Bool = { false }
        /// How often a waiting rescan asks again.
        var powerPollInterval: Duration = .seconds(30)
        /// Maximum consecutive historical catch-up jobs (`waitsForPower`) to
        /// run before stopping the 3.5 GB helper and pausing for
        /// `catchUpBurstCooldown`. Nil means unbounded (tests).
        var catchUpBurstLimit: Int? = nil
        /// Pause between historical catch-up bursts while the helper is
        /// stopped. Newly saved meetings cancel this pause immediately.
        var catchUpBurstCooldown: Duration = .seconds(120)
        /// Optional hook invoked right before the titles helper starts so
        /// another local LLM helper can yield RAM first. Returning `false`
        /// means the other helper is still active, so the queue treats the app
        /// as busy and waits instead of starting the titles helper.
        var beforeEngineStart: (@MainActor () async -> Bool)? = nil
        /// How many times in a row a meeting whose transcript changed under
        /// its job (`.transcriptChanged`) is labeled again from the new file.
        /// Bounded so a file that keeps changing can't hold the queue.
        var transcriptChangedRetries: Int = 2
        /// The person's summary length and instruction, read as each job starts.
        var summaryOptions: @MainActor () -> MeetingTitlesSummaryOptions = { .standard }
    }

    enum Activity: Equatable {
        case idle
        case waitingForBusy
        /// Set by the controller (the queue never does): held for memory.
        case waitingForMemory
        /// Only the rescan is left and the Mac is on battery.
        case waitingForPower
        case labeling
        case engineUnavailable
    }

    typealias JobRunner = @Sendable (MeetingTitlesJob, any MeetingTitlesEngineHost, MeetingTitlesJobRunner.Hooks) async
        -> MeetingTitlesJobResult

    private let host: any MeetingTitlesEngineHost
    private let environment: Environment
    private(set) var pending: [MeetingTitlesJob] = []
    /// Meetings whose speaker review still waits for answers.
    private(set) var held: [MeetingTitlesJob] = []
    /// When each file was last saved through `enqueue` (a counter, not a
    /// clock), so a deferred job goes back in newest-first order.
    private var saveOrder: [String: Int] = [:]
    private var saveCount = 0
    /// Relabels in a row per file after `.transcriptChanged`.
    private var changedRetries: [String: Int] = [:]
    private(set) var activity: Activity = .idle {
        didSet { if activity != oldValue { onActivityChange?(activity) } }
    }
    var onActivityChange: ((Activity) -> Void)?
    var onJobFinished: ((MeetingTitlesJob, MeetingTitlesJobResult) -> Void)?
    var onDrained: (() -> Void)?
    private var drainTask: Task<Void, Never>?
    private var runningJob: Task<MeetingTitlesJobResult, Never>?
    /// The meeting `runningJob` is working on.
    private var running: MeetingTitlesJob?
    private let jobRunner: JobRunner
    /// When something was last seen busy (`environment.now`).
    private(set) var lastBusyAt: TimeInterval?
    private var wasBusy = false
    /// Set once a job passed the quiet period and may have started the
    /// helper; cleared whenever the queue stops it.
    private var engineMayBeRunning = false
    /// The pause between looks at the power source while only the rescan
    /// is left. Anything newly queued ends it early.
    private var powerWait: Task<Void, Never>?

    init(host: any MeetingTitlesEngineHost, environment: Environment, jobRunner: JobRunner? = nil) {
        self.host = host
        self.environment = environment
        self.jobRunner = jobRunner ?? { job, host, hooks in await MeetingTitlesJobRunner.run(job, host: host, hooks: hooks) }
    }

    var isDraining: Bool { drainTask != nil }

    /// A just-saved meeting goes to the front, replacing any older job for
    /// the same file (held ones included). A later save with no evidence of
    /// its own keeps what the waiting or running job knew about the title.
    func enqueue(_ job: MeetingTitlesJob) {
        guard environment.isEnabled() else { return }
        let job = keepingKnownTitleRule(job)
        pending.removeAll { $0.key == job.key }
        held.removeAll { $0.key == job.key }
        pending.insert(job, at: 0)
        changedRetries[job.key] = nil
        saveCount += 1
        saveOrder[job.key] = saveCount
        wake()
    }

    /// Backfill jobs keep the caller's order (newest first) behind anything
    /// already waiting; files already queued or held are left where they are.
    /// A file whose job is running right now is queued again (it may have
    /// changed under the job) with what that job knew about the title.
    /// `waitsForPower` marks the whole-library rescan, which holds off on
    /// battery. A recheck of named files doesn't, and it frees a file the
    /// rescan already queued.
    func enqueueBackfill(_ jobs: [MeetingTitlesJob], waitsForPower: Bool = false) {
        guard environment.isEnabled() else { return }
        var queued = Set(pending.map(\.key) + held.map(\.key))
        for var job in jobs {
            if queued.insert(job.key).inserted {
                job.waitsForPower = waitsForPower
                pending.append(keepingKnownTitleRule(job))
            } else if !waitsForPower, let index = pending.firstIndex(where: { $0.key == job.key }) {
                pending[index].waitsForPower = false
            }
        }
        wake()
    }

    /// A job that has to decide from the file alone takes the title evidence
    /// of a job for the same file that is waiting, held or running. That
    /// evidence only exists in memory, so a later change to the file (the
    /// audio being recompressed, a speaker fix) must not replace it.
    private func keepingKnownTitleRule(_ job: MeetingTitlesJob) -> MeetingTitlesJob {
        guard job.titleRule == .fromFile else { return job }
        let known = (pending + held + [running].compactMap { $0 })
            .first { $0.key == job.key && $0.titleRule != .fromFile }
        guard let known else { return job }
        return MeetingTitlesJob(
            transcriptURL: job.transcriptURL, titleRule: known.titleRule, waitsForPower: job.waitsForPower
        )
    }

    func wake() {
        powerWait?.cancel()
        guard drainTask == nil, !(pending.isEmpty && held.isEmpty), environment.isEnabled() else { return }
        // Utility whoever woke it: the drain awaits the job runner, and a
        // higher-priority drain would escalate it.
        drainTask = Task(priority: .utility) { [weak self] in
            await self?.drain()
        }
    }

    /// Drops everything waiting and cancels a running job; nothing it was
    /// working on gets written. The engine stops after it.
    func cancelAll() {
        pending.removeAll()
        held.removeAll()
        saveOrder.removeAll()
        changedRetries.removeAll()
        runningJob?.cancel()
        powerWait?.cancel()
    }

    /// Waits for the current drain to end (tests and the lab check).
    func waitUntilIdle() async {
        while let task = drainTask { await task.value }
    }

    // MARK: - Busy

    /// A dictation, recording or transcription just started (the app's own
    /// published state said so). Stops a running job now, not on the next
    /// poll, and restarts the quiet period.
    func noteBusyStarted() {
        wasBusy = true
        lastBusyAt = environment.now()
        runningJob?.cancel()
    }

    /// One of the busy sources changed; re-reads `isBusy`.
    func noteBusyChanged() {
        if observeBusy() { runningJob?.cancel() }
    }

    /// Reads `isBusy`, and remembers when it was last true (including the
    /// moment it turned false).
    @discardableResult
    private func observeBusy() -> Bool {
        let busy = environment.isBusy()
        if busy || wasBusy { lastBusyAt = environment.now() }
        wasBusy = busy
        return busy
    }

    /// Seconds of quiet still needed before the helper may start.
    private var remainingQuiet: TimeInterval {
        guard let lastBusyAt else { return 0 }
        return Self.seconds(environment.quietPeriod) - (environment.now() - lastBusyAt)
    }

    /// Cancels any running job, marks the app busy so the queue waits out its
    /// quiet period, and stops the titles helper so an external caller (such as
    /// dictation smart cleanup) can safely claim RAM.
    func yieldEngineToExternalCaller() async {
        noteBusyStarted()
        await stopEngine()
    }

    /// The job runner's gate before `host.start()`. A helper the queue
    /// already has running needs no wait. When `beforeEngineStart` says no
    /// (memory too tight, or another helper still holds it) the job is
    /// deferred: it goes back in the queue instead of waiting here on the
    /// transcript it read, and the quiet period starts over.
    private func waitForQuietPeriod() async -> MeetingTitlesEngineGate {
        while true {
            if Task.isCancelled || !environment.isEnabled() { return .cancelled }
            if engineMayBeRunning { return .start }
            let busy = observeBusy()
            let remaining = remainingQuiet
            if !busy, remaining <= 0 {
                if let beforeEngineStart = environment.beforeEngineStart {
                    let cleared = await beforeEngineStart()
                    if Task.isCancelled || !environment.isEnabled() { return .cancelled }
                    if !cleared {
                        noteDeferred()
                        return .deferred
                    }
                    if observeBusy() {
                        wasBusy = true
                        lastBusyAt = environment.now()
                        activity = .waitingForBusy
                        await environment.sleep(environment.busyPollInterval)
                        continue
                    }
                }
                break
            }
            activity = .waitingForBusy
            await environment.sleep(busy ? environment.busyPollInterval : min(.seconds(remaining), environment.busyPollInterval))
        }
        engineMayBeRunning = true
        activity = .labeling
        return .start
    }

    /// A start was held: wait a whole quiet period before asking again.
    private func noteDeferred() {
        wasBusy = true
        lastBusyAt = environment.now()
        activity = .waitingForBusy
    }

    /// Puts a deferred job back where `enqueue` order says: saved meetings
    /// newest first, then the rescan. A copy queued meanwhile stays and takes
    /// this job's title evidence.
    private func requeueDeferred(_ deferred: MeetingTitlesJob) {
        var job = deferred
        if let index = pending.firstIndex(where: { $0.key == job.key }) {
            // Merge with the copy (a recheck queued meanwhile, possibly behind
            // older meetings), then place the result by save order.
            let copy = pending.remove(at: index)
            job = MeetingTitlesJob(
                transcriptURL: deferred.transcriptURL,
                titleRule: copy.titleRule == .fromFile ? deferred.titleRule : copy.titleRule,
                waitsForPower: deferred.waitsForPower && copy.waitsForPower
            )
        }
        let index: Int?
        if job.waitsForPower {
            index = pending.firstIndex(where: \.waitsForPower)
        } else {
            let order = saveOrder[job.key] ?? 0
            index = pending.firstIndex { $0.waitsForPower || (saveOrder[$0.key] ?? 0) < order }
        }
        pending.insert(job, at: index ?? pending.endIndex)
    }

    private func isAwaitingSpeakerReview(_ url: URL, _ captureID: UUID?) -> Bool {
        environment.isAwaitingSpeakerReview(url, captureID)
    }

    private func stopEngine() async {
        engineMayBeRunning = false
        await host.stop()
    }

    // MARK: - Drain

    private func drain() async {
        defer {
            drainTask = nil
            // A job saved while the engine was stopping starts a new drain.
            if activity != .engineUnavailable, !(pending.isEmpty && held.isEmpty) {
                wake()
            } else {
                onDrained?()
            }
        }
        var consecutiveCatchUpJobs = 0
        while true {
            guard environment.isEnabled() else {
                pending.removeAll()
                held.removeAll()
                saveOrder.removeAll()
                changedRetries.removeAll()
                break
            }
            if pending.isEmpty {
                guard !held.isEmpty else { break }
                // Only meetings waiting on a speaker review are left.
                activity = .waitingForBusy
                consecutiveCatchUpJobs = 0
                await stopEngine()
                await environment.sleep(environment.reviewPollInterval)
                pending.append(contentsOf: held.filter { job in !pending.contains { $0.key == job.key } })
                held.removeAll()
                continue
            }
            if observeBusy() {
                activity = .waitingForBusy
                consecutiveCatchUpJobs = 0
                await stopEngine()
                while observeBusy(), environment.isEnabled() {
                    await environment.sleep(environment.busyPollInterval)
                }
                continue
            }
            // On battery/active-use/thermal hold the rescan waits; anything else queued goes first.
            let holding = pending.contains(where: \.waitsForPower) && environment.holdsCatchUp()
            guard let next = pending.firstIndex(where: { !(holding && $0.waitsForPower) }) else {
                activity = .waitingForPower
                consecutiveCatchUpJobs = 0
                await stopEngine()
                // While the helper stopped: the queue was emptied, the feature
                // went off, or something that needn't wait was queued.
                if pending.isEmpty || !environment.isEnabled() || pending.contains(where: { !$0.waitsForPower }) {
                    continue
                }
                let sleep = environment.sleep
                let interval = environment.powerPollInterval
                let wait = Task { await sleep(interval) }
                powerWait = wait
                await wait.value
                powerWait = nil
                // Meetings held for a speaker review get their look too.
                pending.insert(contentsOf: held.filter { job in !pending.contains { $0.key == job.key } }, at: 0)
                held.removeAll()
                continue
            }
            let job = pending.remove(at: next)
            if !job.waitsForPower { consecutiveCatchUpJobs = 0 }
            activity = .labeling
            // A save of this file while the job runs starts its retries over.
            let savedAtStart = saveOrder[job.key]
            let result = await runWatched(job)
            onJobFinished?(job, result)
            defer {
                if !pending.contains(where: { $0.key == job.key }), !held.contains(where: { $0.key == job.key }) {
                    saveOrder[job.key] = nil
                    changedRetries[job.key] = nil
                }
            }
            // Retries count only changes in a row: a job that got to an end
            // (labeled, nothing to do, failed) clears them for any copy queued.
            switch result {
            case .transcriptChanged, .deferred, .cancelled, .awaitingSpeakerReview, .engineUnavailable: break
            default: changedRetries[job.key] = nil
            }
            switch result {
            case .engineUnavailable:
                // Keep the job; the next save or a retry wakes the queue again.
                pending.insert(job, at: 0)
                activity = .engineUnavailable
                consecutiveCatchUpJobs = 0
                await stopEngine()
                return
            case .cancelled:
                consecutiveCatchUpJobs = 0
                await stopEngine()
                // Busy, not switched off: the meeting goes back to the front.
                // A copy queued meanwhile stays where it is and takes this
                // job's title evidence.
                if environment.isEnabled() {
                    if let index = pending.firstIndex(where: { $0.key == job.key }) {
                        if pending[index].titleRule == .fromFile {
                            // The copy may be one that needn't wait for power.
                            var kept = job
                            kept.waitsForPower = job.waitsForPower && pending[index].waitsForPower
                            pending[index] = kept
                        }
                    } else {
                        pending.insert(job, at: 0)
                    }
                }
            case .deferred:
                // Memory too tight to start the helper (checked again right
                // before the spawn). Back in the queue; the next pick reads
                // the file again, so a rename meanwhile is what gets labeled.
                consecutiveCatchUpJobs = 0
                if engineMayBeRunning { await stopEngine() }
                noteDeferred()
                if environment.isEnabled() { requeueDeferred(job) }
                await environment.sleep(environment.busyPollInterval)
            case .transcriptChanged:
                // The file changed while the model read it. Not every edit
                // tells the queue (a speaker rename in Settings doesn't), so
                // the meeting goes back in the queue now, with this job's
                // title evidence, and the next pick reads the new file. A
                // retry is charged only when no newer save of the file came in
                // while the job ran.
                guard environment.isEnabled(), !held.contains(where: { $0.key == job.key }) else { break }
                if saveOrder[job.key] == savedAtStart {
                    let tries = changedRetries[job.key, default: 0]
                    guard tries < environment.transcriptChangedRetries else { break }
                    changedRetries[job.key] = tries + 1
                }
                // Merged with any copy and placed like a deferred job: saved
                // meetings newest first, then the rescan.
                requeueDeferred(job)
            case .awaitingSpeakerReview:
                if !held.contains(where: { $0.key == job.key }) { held.append(job) }
            default:
                if job.waitsForPower,
                   result == .written || result == .unusableReply || result == .requestFailed,
                   let burstLimit = environment.catchUpBurstLimit,
                   burstLimit > 0 {
                    consecutiveCatchUpJobs += 1
                    if consecutiveCatchUpJobs >= burstLimit,
                       pending.contains(where: \.waitsForPower),
                       !pending.contains(where: { !$0.waitsForPower }) {
                        consecutiveCatchUpJobs = 0
                        activity = .waitingForPower
                        await stopEngine()
                        if pending.isEmpty || !environment.isEnabled() || pending.contains(where: { !$0.waitsForPower }) {
                            continue
                        }
                        let sleep = environment.sleep
                        let cooldown = environment.catchUpBurstCooldown
                        let wait = Task { await sleep(cooldown) }
                        powerWait = wait
                        await wait.value
                        powerWait = nil
                    }
                }
            }
        }
        activity = .idle
        await stopEngine()
    }

    /// Runs one job. The start signal cancels it at once; a poll every
    /// `runningPollInterval` is the backstop for busy sources without one.
    private func runWatched(_ job: MeetingTitlesJob) async -> MeetingTitlesJobResult {
        let host = self.host
        let runner = jobRunner
        let hooks = MeetingTitlesJobRunner.Hooks(
            isAwaitingSpeakerReview: { [weak self] url, captureID in
                await self?.isAwaitingSpeakerReview(url, captureID) ?? false
            },
            mayStartEngine: { [weak self] in
                await self?.waitForQuietPeriod() ?? .cancelled
            },
            summaryOptions: environment.summaryOptions()
        )
        let task = Task.detached(priority: .utility) { await runner(job, host, hooks) }
        runningJob = task
        running = job
        let watcher = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.environment.sleep(self.environment.runningPollInterval)
                if Task.isCancelled { return }
                if self.observeBusy()
                    || !self.environment.isEnabled()
                    || (job.waitsForPower
                        && self.environment.holdsCatchUp()
                        && !self.pending.contains(where: { $0.key == job.key && !$0.waitsForPower })) {
                    task.cancel()
                    return
                }
            }
        }
        let result = await task.value
        watcher.cancel()
        runningJob = nil
        running = nil
        return result
    }

    nonisolated static func seconds(_ duration: Duration) -> TimeInterval {
        let parts = duration.components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}
