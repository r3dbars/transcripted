// MicActivityMonitor.swift
// Ad-hoc call detection (docs/auto-call-detection-spec.md, Phase 1).
//
// Watches which processes are *currently holding the mic input* using the modern
// Core Audio process-object API (macOS 14.2+) and emits the set of non-self
// bundle IDs in a call. This reads metadata only — no audio is tapped and no
// NSAudioCaptureUsageDescription TCC permission is required (confirmed by the
// Phase 0 spike). The detector turns that set into a prompt.
//
// Threading (root AGENTS.md CoreAudio rules): all CoreAudio reads, listeners,
// and mutable state are confined to a single serial utility queue. We never do
// heavy work in a property-listener callback beyond scheduling a scan, and we
// hop to the main actor to deliver results. The class is `@unchecked Sendable`
// because mutable runtime state is touched only on `queue`; assign `onChange`
// before `start()` and do not mutate it while the monitor is running.
//
// Why a backstop poll on top of listeners: the Phase 0 spike found that a call
// starting does NOT change kAudioHardwarePropertyProcessObjectList — the browser
// helper process already exists; only its IsRunningInput flag flips. So a pure
// process-list listener would miss the start. We listen on the input device's
// "is running somewhere" edge for low latency on the common path, and run a
// periodic process-object scan as a correctness guarantee for any edge a listener
// doesn't catch. That second case is more common than it sounds: the edge fires
// only on a 0→1 transition of the *default* input device's aggregate running
// state, so a call that starts while the device is already running (another app
// holds the mic, our own warmup touched it) or on a non-default device never
// trips the listener and falls entirely to the poll. The original 60s poll meant
// such calls surfaced up to a minute late — or, for a short call, never. The poll
// is now a few seconds (`pollInterval`); the process-object reads it performs are
// cheap, so this is the high-value reliability fix for "spontaneous browser calls
// feel invisible."
//
// Why a sustain gate: with a fast poll the raw signal would also fire on
// momentary mic access (a voice search, a permission probe). We pass every scan
// through `SustainedActivityConfirmer` and only emit a bundle once it has held
// the mic continuously for `sustainInterval`, re-scanning at the confirmation
// deadline so a genuine call still surfaces within a couple of seconds. This is
// the on-device "is this really a call?" check that lets us be aggressive on
// latency without prompting on every blip.
//
// Output side (listen-only call detection): the same process objects also expose
// kAudioProcessPropertyIsRunningOutput, so each scan additionally collects which
// *native conferencing apps* are playing audio output. That is the signal for
// the call the mic and camera both miss — a listen-only or hard-muted join where
// remote people are talking but nothing on this Mac holds the mic. Output is
// scoped to native conferencing families only (`MeetingPromptProvider
// .audioOutputProvider`): browser/media output is dominated by non-call playback
// and never enters the confirmer, so Spotify or YouTube cannot churn emissions.
// Output uses a longer sustain than the mic because conferencing apps also play
// short notification sounds (message dings, join chimes) that must not prompt.
//
// Browser output is collected separately and only while that same browser holds
// the mic (`browserCallOutputBundleIDs`). It never prompts on its own; it is
// corroboration that an unrecognized browser mic is a conversation, not web
// dictation or a screen recorder. Scoping it to "this browser is also on the
// mic" keeps music in another browser from ever entering it. It is per
// process, so the same browser's other tabs (YouTube, a voice assistant
// talking back) do count; that is why it only shortens the wait.
//
// Call-end evidence reads every process identity fresh. Successful cold reads
// also warm the start filter's label cache, avoiding a redundant label read.
// Active start rows still revalidate identity; required fresh safety reads stay.
// The start filter only probes provider-mappable bundles (and failed labels),
// while the one-shot `currentMicInputBundleIDs` (Boost Mic) stays unfiltered.

import CoreAudio
import Foundation

@available(macOS 14.0, *)
final class MicActivityMonitor: @unchecked Sendable {
    /// Raw source activity for end detection, emitted on every scan. A failed
    /// read is unknown; the start detector's empty/false fallback cannot stop a call.
    var onCallActivitySnapshot: (@MainActor @Sendable (MeetingCallActivitySnapshot) -> Void)?
    /// Delivered on the main actor with the set of non-self bundle IDs currently
    /// holding the mic input. An empty set is the explicit "inactive" edge (the
    /// last mic user stopped). Assign before calling `start()` and do not mutate
    /// while running.
    var onChange: (@MainActor @Sendable (Set<String>) -> Void)?
    /// Delivered on the main actor with the set of native conferencing bundle IDs
    /// confirmed to be playing audio output (the listen-only call signal). An
    /// empty set is the explicit "inactive" edge. Assign before calling `start()`
    /// and do not mutate while running.
    var onOutputChange: (@MainActor @Sendable (Set<String>) -> Void)?
    /// Delivered on the main actor with the browser processes playing audio
    /// while their browser family also holds the mic. Corroboration for the
    /// browser-call evidence rules only; never a prompt by itself. Assign
    /// before calling `start()` and do not mutate while running.
    var onBrowserOutputChange: (@MainActor @Sendable (Set<String>) -> Void)?
    /// Injected accessor for the shared `DefaultInputDeviceMonitor` facade
    /// (start/addObserver/removeObserver over the single
    /// `kAudioHardwarePropertyDefaultInputDevice` registration — see that
    /// file's header). Assign before calling `start()`, same contract as
    /// `onChange`/`onOutputChange` above; wired up in TranscriptedApp.swift.
    /// Kept as an injected protocol dependency rather than a direct
    /// `DefaultInputDeviceMonitor.shared` reference so this file — compiled
    /// standalone by the fast-test runner for the pure attribution helpers
    /// below (`Tests/MicActivityMonitorTests.swift`) — never has to pull in
    /// `DefaultInputDeviceMonitor.swift`'s EventReporter/CoreAudioInputDeviceLookup
    /// dependency graph. If left unset, this monitor keeps working — it just
    /// loses the fast device-reattach path and falls back to catching a mic
    /// switch on the next backstop poll (`pollInterval`, a few seconds).
    var defaultInputDeviceMonitor: DefaultInputDeviceSubscribing?

    private let ownBundleID: String
    private let queue = DispatchQueue(label: "MicActivityMonitor.process-objects", qos: .utility)
    private let debounceInterval: TimeInterval
    private let pollInterval: TimeInterval
    private let sustainInterval: TimeInterval
    private let outputSustainInterval: TimeInterval

    // All of the following are touched only on `queue`.
    private var started = false
    private var systemListeners: [(address: AudioObjectPropertyAddress, block: AudioObjectPropertyListenerBlock)] = []
    private var deviceListener: (device: AudioObjectID, address: AudioObjectPropertyAddress, block: AudioObjectPropertyListenerBlock)?
    /// Subscription on the shared `DefaultInputDeviceMonitor` (see that
    /// file's header) that replaces this monitor's former direct
    /// `kAudioHardwarePropertyDefaultInputDevice` registration. Set/cleared
    /// only on `queue`, same as every other listener handle here, even
    /// though the subscribe/unsubscribe calls themselves have to hop to the
    /// main actor — see `subscribeToDefaultInputDeviceChanges`.
    private var defaultInputObserverToken: DefaultInputDeviceObserverToken?
    /// Bumped on every `start()`/`stop()` transition. The cross-actor hop in
    /// `subscribeToDefaultInputDeviceChanges` captures the generation at the
    /// moment it's kicked off; if `startGeneration` has moved on by the time
    /// the hop completes (a `stop()` — or a `stop()` then `start()` — ran in
    /// between), that subscription belongs to a superseded cycle and must be
    /// unsubscribed immediately instead of stored (codex review of PR #1640,
    /// P2: without this, a stale subscription from a superseded `start()`
    /// could win a race against the current one and get stored over it,
    /// leaking the current cycle's subscription so it keeps firing after
    /// `stop()`). See `MicActivityMonitorSubscriptionOutcome`.
    private var startGeneration = 0
    private var backstopTimer: DispatchSourceTimer?
    private var debounceWorkItem: DispatchWorkItem?
    private var sustainWorkItem: DispatchWorkItem?
    private var activeSince: [String: Date] = [:]
    private var outputActiveSince: [String: Date] = [:]
    private var browserOutputActiveSince: [String: Date] = [:]
    private var lastEmitted: Set<String>?
    private var lastEmittedOutput: Set<String>?
    private var lastEmittedBrowserOutput: Set<String>?
    /// Bundle IDs read in earlier scans, by process object. See
    /// `processAudioScan`.
    private var processBundleIDs: [AudioObjectID: String] = [:]

    init(
        ownBundleID: String = Bundle.main.bundleIdentifier ?? "",
        debounceInterval: TimeInterval = 1.0,
        pollInterval: TimeInterval = 5.0,
        sustainInterval: TimeInterval = 3.0,
        outputSustainInterval: TimeInterval = 10.0
    ) {
        self.ownBundleID = ownBundleID
        self.debounceInterval = debounceInterval
        self.pollInterval = pollInterval
        self.sustainInterval = sustainInterval
        self.outputSustainInterval = outputSustainInterval
    }

    deinit {
        backstopTimer?.cancel()
        debounceWorkItem?.cancel()
        sustainWorkItem?.cancel()
        // Listener removal is HAL IPC; never run it on whatever thread drops
        // the last reference (possibly main). Hand it to `queue`, where
        // `stop()` removes listeners too.
        let queue = queue
        let systemListeners = systemListeners
        let deviceListener = deviceListener
        if !systemListeners.isEmpty || deviceListener != nil {
            queue.async {
                for var listener in systemListeners {
                    AudioObjectRemovePropertyListenerBlock(
                        AudioObjectID(kAudioObjectSystemObject), &listener.address, queue, listener.block
                    )
                }
                if var listener = deviceListener {
                    AudioObjectRemovePropertyListenerBlock(listener.device, &listener.address, queue, listener.block)
                }
            }
        }
        if let token = defaultInputObserverToken, let monitor = defaultInputDeviceMonitor {
            Task { @MainActor [monitor] in
                monitor.removeObserver(token)
            }
        }
    }

    // MARK: - Lifecycle (called on the main actor)

    func start() {
        queue.async { [weak self] in
            guard let self, !self.started else { return }
            self.started = true
            self.startGeneration += 1
            self.installListeners()
            self.startBackstopTimer()
            self.scanAndEmit()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self, self.started else { return }
            self.started = false
            self.startGeneration += 1
            self.removeListeners()
            self.backstopTimer?.cancel()
            self.backstopTimer = nil
            self.debounceWorkItem?.cancel()
            self.debounceWorkItem = nil
            self.sustainWorkItem?.cancel()
            self.sustainWorkItem = nil
            self.activeSince = [:]
            self.outputActiveSince = [:]
            self.browserOutputActiveSince = [:]
            self.processBundleIDs = [:]
            self.lastEmitted = nil
            self.lastEmittedOutput = nil
            self.lastEmittedBrowserOutput = nil
        }
    }

    // MARK: - Pure decision helpers (unit-tested; no CoreAudio)

    /// Whether an in-flight `DefaultInputDeviceMonitor` subscription (kicked
    /// off from `subscribeToDefaultInputDeviceChanges` during some `start()`
    /// call) should be stored once its cross-actor hop finishes, or dropped
    /// as stale. Split out as a pure decision so the start→stop→start race
    /// fix is unit-testable without touching CoreAudio or `Task` timing —
    /// see `startGeneration`'s doc comment for the scenario this guards
    /// against.
    enum SubscriptionOutcome: Equatable {
        case store
        case dropStale

        static func decide(isStarted: Bool, currentGeneration: Int, capturedGeneration: Int) -> SubscriptionOutcome {
            (isStarted && currentGeneration == capturedGeneration) ? .store : .dropStale
        }
    }

    /// Bundle IDs of processes that hold the mic input, minus our own. Pulled out
    /// of the CoreAudio path so the attribution + self-exclusion logic is testable
    /// without a live device.
    static func micUsingBundleIDs(
        from processes: [(bundleID: String?, isRunningInput: Bool)],
        ownBundleID: String
    ) -> Set<String> {
        let active = processes.compactMap { $0.isRunningInput ? $0.bundleID : nil }
        return nonSelfBundleIDs(Set(active), ownBundleID: ownBundleID)
    }

    /// Drops our own bundle ID (and any helper child of it) so we never treat our
    /// own capture as a detected call. Belt-and-suspenders with the detector's
    /// `isOwnCaptureActive` gate.
    static func nonSelfBundleIDs(_ bundleIDs: Set<String>, ownBundleID: String) -> Set<String> {
        guard !ownBundleID.isEmpty else { return bundleIDs }
        return bundleIDs.filter { !$0.matchesBundleFamily(ownBundleID) }
    }

    /// Bundle IDs of *native conferencing* processes currently playing audio
    /// output, minus our own. Deliberately narrower than the mic side: only
    /// bundles that map to a native provider via
    /// `MeetingPromptProvider.audioOutputProvider` count, so browsers and media
    /// apps never enter the sustain confirmer and cannot churn emissions. This is
    /// the listen-only / hard-muted call signal.
    static func callOutputBundleIDs(
        from processes: [(bundleID: String?, isRunningOutput: Bool)],
        ownBundleID: String
    ) -> Set<String> {
        let active = processes.compactMap { process -> String? in
            guard process.isRunningOutput, let bundleID = process.bundleID else { return nil }
            guard MeetingPromptProvider.audioOutputProvider(forBundleID: bundleID) != nil else { return nil }
            return bundleID
        }
        return nonSelfBundleIDs(Set(active), ownBundleID: ownBundleID)
    }

    /// Browser processes playing audio output whose browser family also has a
    /// process holding the mic right now. Empty whenever no browser is on the
    /// mic, so ordinary browser playback never reaches the confirmer.
    static func browserCallOutputBundleIDs(
        from processes: [(bundleID: String?, isRunningOutput: Bool)],
        micBundleIDs: Set<String>
    ) -> Set<String> {
        let micFamilies = Set(micBundleIDs.compactMap(MeetingPromptProvider.browserFamily(forBundleID:)))
        guard !micFamilies.isEmpty else { return [] }
        return Set(processes.compactMap { process -> String? in
            guard process.isRunningOutput,
                  let bundleID = process.bundleID,
                  let family = MeetingPromptProvider.browserFamily(forBundleID: bundleID),
                  micFamilies.contains(family) else { return nil }
            return bundleID
        })
    }

    /// Whether a scan should read a process's running flags, from the bundle
    /// ID read first. Every consumer of the three sets only acts on bundles
    /// that map to a provider (`micInputProvider`: native conferencing apps
    /// and browsers), so other processes are skipped. A failed read (`nil`)
    /// fails open and is probed; `""` (no bundle) and our own family are
    /// dropped downstream anyway. Widen this if a consumer ever needs more.
    static func shouldProbe(bundleID: String?, ownBundleID: String) -> Bool {
        guard let bundleID else { return true }
        guard !bundleID.isEmpty else { return false }
        if !ownBundleID.isEmpty, bundleID.matchesBundleFamily(ownBundleID) { return false }
        return MeetingPromptProvider.micInputProvider(forBundleID: bundleID) != nil
    }

    /// One scan's process rows, with the CoreAudio reads injected so the
    /// filtering is testable. Reads each process's bundle ID (`label`) first
    /// and only probes the ones `shouldProbe` keeps. Output is read for
    /// native conferencing processes always, for browser processes only
    /// when some browser holds the mic this scan (the only time browser
    /// output is used), and for unlabeled processes always. A process with
    /// a flag set gets a fresh `bundleID` read, and that value is what the
    /// row carries, as before this filter existed.
    static func probedProcessAudioState<Object>(
        objects: [Object],
        ownBundleID: String,
        label: (Object) -> String?,
        bundleID: (Object) -> String?,
        isRunningInput: (Object) -> Bool,
        isRunningOutput: (Object) -> Bool
    ) -> [(bundleID: String?, isRunningInput: Bool, isRunningOutput: Bool)] {
        let probed: [(object: Object, label: String?, isRunningInput: Bool, freshBundleID: String?)] =
            objects.compactMap { object in
                let objectLabel = label(object)
                guard shouldProbe(bundleID: objectLabel, ownBundleID: ownBundleID) else { return nil }
                let input = isRunningInput(object)
                return (object, objectLabel, input, input ? bundleID(object) : nil)
            }
        let browserHoldsMic = probed.contains { row in
            row.isRunningInput
                && row.freshBundleID.flatMap(MeetingPromptProvider.browserFamily(forBundleID:)) != nil
        }
        return probed.map { row in
            let readsOutput: Bool
            if let objectLabel = row.label {
                readsOutput = MeetingPromptProvider.audioOutputProvider(forBundleID: objectLabel) != nil
                    || (browserHoldsMic && MeetingPromptProvider.browserFamily(forBundleID: objectLabel) != nil)
            } else {
                readsOutput = true
            }
            let output = readsOutput && isRunningOutput(row.object)
            let fresh = row.isRunningInput ? row.freshBundleID : (output ? bundleID(row.object) : nil)
            return (bundleID: fresh, isRunningInput: row.isRunningInput, isRunningOutput: output)
        }
    }

    // MARK: - Scanning (on `queue`)

    private func scheduleDebouncedScan() {
        debounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.scanAndEmit() }
        debounceWorkItem = item
        queue.asyncAfter(deadline: .now() + debounceInterval, execute: item)
    }

    /// One call-activity read right now, on `queue` like every other HAL
    /// read, delivered on main. The call-end countdown uses it at zero.
    func sampleCallActivityNow(_ completion: @escaping @MainActor @Sendable (MeetingCallActivitySnapshot) -> Void) {
        let ownBundleID = ownBundleID
        queue.async {
            let snapshot = autoreleasepool {
                Self.currentCallActivitySnapshot(ownBundleID: ownBundleID)
            }
            DispatchQueue.main.async { completion(snapshot) }
        }
    }

    private func scanAndEmit() {
        autoreleasepool {
            let sampledAt = ProcessInfo.processInfo.systemUptime
            let snapshotCallback = onCallActivitySnapshot
            let scan = Self.processAudioScan(
                objects: Self.processObjectIDsIfAvailable(), ownBundleID: ownBundleID,
                cachedLabels: &processBundleIDs, rawBundleID: Self.rawBundleIDProperty,
                input: { Self.runningProperty($0, selector: kAudioProcessPropertyIsRunningInput) },
                output: { Self.runningProperty($0, selector: kAudioProcessPropertyIsRunningOutput) },
                snapshotReady: { reading in
                    var snapshot = reading
                    snapshot.sampledAt = sampledAt
                    let stampedSnapshot = snapshot
                    DispatchQueue.main.async { snapshotCallback?(stampedSnapshot) }
                }
            )
            let processes = scan.processes
            let now = Date()

            let micRaw = Self.micUsingBundleIDs(
                from: processes.map { (bundleID: $0.bundleID, isRunningInput: $0.isRunningInput) },
                ownBundleID: ownBundleID
            )
            let micOutcome = SustainedActivityConfirmer.confirm(
                raw: micRaw,
                activeSince: activeSince,
                now: now,
                sustain: sustainInterval
            )
            activeSince = micOutcome.activeSince

            let outputRaw = Self.callOutputBundleIDs(
                from: processes.map { (bundleID: $0.bundleID, isRunningOutput: $0.isRunningOutput) },
                ownBundleID: ownBundleID
            )
            let outputOutcome = SustainedActivityConfirmer.confirm(
                raw: outputRaw,
                activeSince: outputActiveSince,
                now: now,
                sustain: outputSustainInterval
            )
            outputActiveSince = outputOutcome.activeSince

            // Keyed off the raw mic set so the corroboration is already confirmed
            // by the time the mic itself clears its sustain gate.
            let browserOutputRaw = Self.browserCallOutputBundleIDs(
                from: processes.map { (bundleID: $0.bundleID, isRunningOutput: $0.isRunningOutput) },
                micBundleIDs: micRaw
            )
            let browserOutputOutcome = SustainedActivityConfirmer.confirm(
                raw: browserOutputRaw,
                activeSince: browserOutputActiveSince,
                now: now,
                sustain: sustainInterval
            )
            browserOutputActiveSince = browserOutputOutcome.activeSince

            // Re-scan exactly when the next pending bundle (any side) would cross
            // its sustain threshold, so a real call surfaces ~sustain after it starts
            // rather than waiting for the next backstop poll.
            let nextDeadline = [
                micOutcome.nextDeadline,
                outputOutcome.nextDeadline,
                browserOutputOutcome.nextDeadline,
            ].compactMap { $0 }.min()
            scheduleSustainScan(at: nextDeadline, now: now)

            if micOutcome.confirmed != lastEmitted {
                lastEmitted = micOutcome.confirmed
                let callback = onChange
                let users = micOutcome.confirmed
                DispatchQueue.main.async { callback?(users) }
            }

            if outputOutcome.confirmed != lastEmittedOutput {
                lastEmittedOutput = outputOutcome.confirmed
                let callback = onOutputChange
                let users = outputOutcome.confirmed
                DispatchQueue.main.async { callback?(users) }
            }

            if browserOutputOutcome.confirmed != lastEmittedBrowserOutput {
                lastEmittedBrowserOutput = browserOutputOutcome.confirmed
                let callback = onBrowserOutputChange
                let users = browserOutputOutcome.confirmed
                DispatchQueue.main.async { callback?(users) }
            }
        }
    }

    private func scheduleSustainScan(at deadline: Date?, now: Date) {
        sustainWorkItem?.cancel()
        guard let deadline else {
            sustainWorkItem = nil
            return
        }
        let item = DispatchWorkItem { [weak self] in self?.scanAndEmit() }
        sustainWorkItem = item
        queue.asyncAfter(deadline: .now() + max(0, deadline.timeIntervalSince(now)), execute: item)
    }

    private func startBackstopTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        // Leeway lets macOS batch this wake with others while the app idles.
        timer.schedule(deadline: .now() + pollInterval, repeating: pollInterval, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in self?.scanAndEmit() }
        backstopTimer = timer
        timer.resume()
    }

    // MARK: - Listeners (on `queue`)

    private func installListeners() {
        // Process list changes catch a new conferencing app registering audio
        // (e.g. Zoom.app launching). The device "running somewhere" edge catches a
        // call starting/stopping on the default input. Default-device changes let
        // us re-point the running-somewhere listener when the user switches mics.
        addSystemListener(kAudioHardwarePropertyProcessObjectList)
        subscribeToDefaultInputDeviceChanges()
        reattachDeviceListener()
    }

    // Migrated to the shared `DefaultInputDeviceMonitor` (codebase audit
    // 2026-08 — see that file's header). This class's own former
    // `kAudioHardwarePropertyDefaultInputDevice` registration ran directly on
    // `queue`, matching its documented threading contract (CoreAudio
    // reads/listeners/mutable state confined to one serial queue). The shared
    // monitor is `@MainActor` and delivers on the main actor instead, so the
    // subscription closure re-hops onto `queue` before touching anything —
    // preserving that contract at the cost of one extra dispatch-queue
    // turnaround (sub-millisecond) ahead of the existing 1s
    // `scheduleDebouncedScan` debounce, which is not observable.
    //
    // isSelfWrite policy: handle unconditionally (ignore the flag). This
    // consumer never writes kAudioHardwarePropertyDefaultInputDevice, and
    // pre-migration it saw *every* notification — including
    // PersistentDictationInputController's self-reassertion writes — and
    // always ran `reattachDeviceListener()` in reaction (codex review of PR
    // #1640, P2: an earlier version of this migration had the monitor
    // globally swallow self-write notifications, which silently starved this
    // consumer of events it relied on and degraded call detection to the
    // multi-second backstop poll). Reacting to a self-write here is,
    // and always was, harmless read-only housekeeping — it just re-points
    // the "running somewhere" listener at whatever the current default input
    // is.
    private func subscribeToDefaultInputDeviceChanges() {
        guard let monitor = defaultInputDeviceMonitor else { return }
        let capturedGeneration = startGeneration
        Task { @MainActor [weak self, monitor] in
            guard let self else { return }
            monitor.start()
            let token = monitor.addObserver { [weak self] _ in
                self?.queue.async { [weak self] in
                    self?.reattachDeviceListener()
                    self?.scheduleDebouncedScan()
                }
            }
            self.queue.async {
                switch SubscriptionOutcome.decide(
                    isStarted: self.started,
                    currentGeneration: self.startGeneration,
                    capturedGeneration: capturedGeneration
                ) {
                case .store:
                    self.defaultInputObserverToken = token
                case .dropStale:
                    // Either stop() ran before this hop finished, or a
                    // stop()-then-start() cycle did — either way this
                    // subscription belongs to a superseded `start()` and must
                    // not be stored (it would either dangle past `stop()` or
                    // clobber the current cycle's token and leak this one).
                    Task { @MainActor in
                        monitor.removeObserver(token)
                    }
                }
            }
        }
    }

    private func unsubscribeFromDefaultInputDeviceChanges() {
        guard let token = defaultInputObserverToken, let monitor = defaultInputDeviceMonitor else {
            defaultInputObserverToken = nil
            return
        }
        defaultInputObserverToken = nil
        Task { @MainActor [monitor] in
            monitor.removeObserver(token)
        }
    }

    private func addSystemListener(_ selector: AudioObjectPropertySelector) {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleDebouncedScan()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, queue, block
        )
        if status == noErr {
            systemListeners.append((address, block))
        }
    }

    private func reattachDeviceListener() {
        removeDeviceListener()
        guard let device = defaultInputDeviceID() else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleDebouncedScan()
        }
        let status = AudioObjectAddPropertyListenerBlock(device, &address, queue, block)
        if status == noErr {
            deviceListener = (device, address, block)
        }
    }

    private func removeListeners() {
        for var listener in systemListeners {
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &listener.address, queue, listener.block
            )
        }
        systemListeners.removeAll()
        removeDeviceListener()
        unsubscribeFromDefaultInputDeviceChanges()
    }

    private func removeDeviceListener() {
        guard var listener = deviceListener else { return }
        AudioObjectRemovePropertyListenerBlock(listener.device, &listener.address, queue, listener.block)
        deviceListener = nil
    }

    // MARK: - CoreAudio reads (on `queue`, or any background thread for the
    // static one-shot; read-only apart from the `processBundleIDs` cache)

    /// Shares one inventory and warms only missing filter labels from the fresh
    /// end-evidence read. End evidence never falls back to a cached identity;
    /// failed/empty cold reads still retry, and active rows revalidate identity.
    static func processAudioScan<Object: Hashable>(
        objects: [Object]?,
        ownBundleID: String,
        cachedLabels: inout [Object: String],
        rawBundleID: (Object) -> String?,
        input: (Object) -> Bool?,
        output: (Object) -> Bool?,
        snapshotReady: (MeetingCallActivitySnapshot) -> Void
    ) -> (snapshot: MeetingCallActivitySnapshot, processes: [(bundleID: String?, isRunningInput: Bool, isRunningOutput: Bool)]) {
        let live = Set(objects ?? [])
        cachedLabels = cachedLabels.filter { live.contains($0.key) }
        // Memoize per-object input/output flag reads within this single scan so
        // pass 2 (`probedProcessAudioState`) reuses pass 1's fresh CoreAudio
        // answers instead of querying the same flags twice in one tick. Never
        // persisted across scans. Only successful reads are kept: a failed
        // (nil) read in pass 1 gets its own fresh retry in pass 2.
        var scanInputFlags: [Object: Bool] = [:]
        var scanOutputFlags: [Object: Bool] = [:]
        let snapshot = MeetingCallActivitySnapshot.read(
            objects: objects, ownBundleID: ownBundleID,
            bundleID: { object in
                let fresh = rawBundleID(object)
                if cachedLabels[object] == nil, let fresh, !fresh.isEmpty {
                    cachedLabels[object] = fresh
                }
                return fresh
            },
            input: { object in
                let value = input(object)
                if let value { scanInputFlags[object] = value }
                return value
            },
            output: { object in
                let value = output(object)
                if let value { scanOutputFlags[object] = value }
                return value
            }
        )
        snapshotReady(snapshot)
        let processes = probedProcessAudioState(
            objects: objects ?? [], ownBundleID: ownBundleID,
            label: { object in
                if let known = cachedLabels[object] { return known }
                let label = rawBundleID(object)
                if let label, !label.isEmpty { cachedLabels[object] = label }
                return label
            },
            bundleID: { object in rawBundleID(object).flatMap { $0.isEmpty ? nil : $0 } },
            isRunningInput: { object in
                if let seen = scanInputFlags[object] { return seen }
                return input(object) ?? false
            },
            isRunningOutput: { object in
                if let seen = scanOutputFlags[object] { return seen }
                return output(object) ?? false
            }
        )
        return (snapshot, processes)
    }

    /// Pure filtered mic-input read: reads each process's bundle ID first and
    /// only queries `isRunningInput` for non-self bundles matching `matching`.
    /// Unreadable/empty bundle IDs are already ignored by `micUsingBundleIDs`.
    static func filteredMicUsingBundleIDs<Object>(
        objects: [Object],
        ownBundleID: String,
        bundleID: (Object) -> String?,
        matching: (String) -> Bool = { _ in true },
        isRunningInput: (Object) -> Bool
    ) -> Set<String> {
        let processes: [(bundleID: String?, isRunningInput: Bool)] = objects.compactMap { object in
            guard let id = bundleID(object), !id.isEmpty else { return nil }
            if !ownBundleID.isEmpty, id.matchesBundleFamily(ownBundleID) { return nil }
            guard matching(id) else { return nil }
            return (bundleID: id, isRunningInput: isRunningInput(object))
        }
        return micUsingBundleIDs(from: processes, ownBundleID: ownBundleID)
    }

    /// One-shot read of which non-self processes hold the mic input right
    /// now, with no sustain gate and no listeners. For a decision the user
    /// just made (Boost Mic), not for call detection. Reads process metadata
    /// only; call it off the main thread.
    static func currentMicInputBundleIDs(
        ownBundleID: String = Bundle.main.bundleIdentifier ?? "",
        matching: (String) -> Bool = { _ in true }
    ) -> Set<String> {
        autoreleasepool {
            filteredMicUsingBundleIDs(
                objects: processObjectIDs(),
                ownBundleID: ownBundleID,
                bundleID: bundleIDProperty,
                matching: matching,
                isRunningInput: isRunningInputProperty
            )
        }
    }

    private static func processObjectIDs() -> [AudioObjectID] {
        processObjectIDsIfAvailable() ?? []
    }

    private static func processObjectIDsIfAvailable() -> [AudioObjectID]? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize
        ) == noErr else { return nil }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        guard count > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: count)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &ids
        )
        return status == noErr ? ids : nil
    }

    private static func currentCallActivitySnapshot(ownBundleID: String) -> MeetingCallActivitySnapshot {
        // Stamped before the reads: the snapshot describes the audio system at
        // the instant the scan starts. Stamping after the reads would let a slow
        // scan claim it observed a state that only existed after the call-end
        // deadline it has to prove.
        let sampledAt = ProcessInfo.processInfo.systemUptime
        var snapshot = MeetingCallActivitySnapshot.read(objects: processObjectIDsIfAvailable(), ownBundleID: ownBundleID,
            bundleID: rawBundleIDProperty,
            input: { runningProperty($0, selector: kAudioProcessPropertyIsRunningInput) },
            output: { runningProperty($0, selector: kAudioProcessPropertyIsRunningOutput) })
        snapshot.sampledAt = sampledAt
        return snapshot
    }

    private static func runningProperty(_ object: AudioObjectID,
                                        selector: AudioObjectPropertySelector) -> Bool? {
        var address = AudioObjectPropertyAddress(mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
        return status == noErr ? value != 0 : nil
    }

    private static func isRunningInputProperty(_ object: AudioObjectID) -> Bool {
        runningProperty(object, selector: kAudioProcessPropertyIsRunningInput) ?? false
    }

    private static func bundleIDProperty(_ object: AudioObjectID) -> String? {
        guard let bundleID = rawBundleIDProperty(object) else { return nil }
        return bundleID.isEmpty ? nil : bundleID
    }

    /// The process's bundle ID as CoreAudio reports it: `nil` only when the
    /// read itself failed, `""` for a process with no bundle (a daemon).
    /// `shouldProbe` needs that difference: it fails open on `nil`.
    private static func rawBundleIDProperty(_ object: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var unmanaged: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &unmanaged)
        guard status == noErr, let unmanaged else { return nil }
        return unmanaged.takeRetainedValue() as String
    }

    private func defaultInputDeviceID() -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        )
        guard status == noErr, deviceID != 0 else { return nil }
        return deviceID
    }
}
