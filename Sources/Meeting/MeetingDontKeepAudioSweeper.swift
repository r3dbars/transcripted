import Foundation

/// Runs "Don't keep" early deletion over the capture library when something
/// may have made a meeting done: a meeting saved, a speaker review closed,
/// transcription work finished, the Speakers page changed, the setting was
/// picked, the app launched, or the voice-model migration ended. It also
/// sweeps every `periodicInterval`, so the 7-day fallback reaches a meeting
/// whose speakers are never named even while the app stays open for days
/// without another save. When the session can't answer safely (no context)
/// a sweep still runs, with the fallback only.
///
/// Inert until the app installs it (`MeetingSessionController
/// .installDontKeepAudioSweeper()`), and a no-op unless meeting audio is set
/// to "Don't keep". One sweep at a time; a request during a sweep runs one
/// more afterwards. Each deletion still rereads the setting, the transcript
/// and its star under the transcript serializer
/// (`MeetingAudioStorageManager.pruneRetainedAudio`).
@MainActor
final class MeetingDontKeepAudioSweeper {
    static let shared = MeetingDontKeepAudioSweeper()

    /// Removes what's ready and returns how many meetings lost their audio.
    /// A nil context means the 7-day fallback only.
    typealias Sweep = @Sendable (MeetingDontKeepAudioContext?) async -> Int

    /// How often an installed sweeper checks again on its own.
    nonisolated static let defaultPeriodicInterval: TimeInterval = 6 * 60 * 60

    /// How long to wait for another pass that is still mixing or recompressing.
    static let busyRetryDelay: TimeInterval = 10

    private let windowProvider: @MainActor () -> AudioRetentionWindow
    private let isMaintenanceRunning: @Sendable () -> Bool
    private let sleep: @Sendable (TimeInterval) async -> Void
    private let onRemoved: @MainActor (Int) -> Void
    private let periodicInterval: TimeInterval?
    private var periodicTask: Task<Void, Never>?
    private var contextProvider: (@MainActor () -> MeetingDontKeepAudioContext?)?
    private var sweep: Sweep?
    private weak var notificationCenter: NotificationCenter?
    private var observers: [NSObjectProtocol] = []
    private var isSweeping = false
    private var busyRetryPending = false
    private var sweepAgain = false
    private(set) var completedSweeps = 0

    init(
        windowProvider: @escaping @MainActor () -> AudioRetentionWindow = { AudioStoragePreferences.deleteAudioAfter() },
        isMaintenanceRunning: @escaping @Sendable () -> Bool = { MeetingAudioStorageManager.isRetainedAudioMaintenanceRunning },
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        },
        onRemoved: @escaping @MainActor (Int) -> Void = { _ in
            CaptureLibraryChangeBroadcaster.shared.noteLibraryWideChange()
        },
        periodicInterval: TimeInterval? = MeetingDontKeepAudioSweeper.defaultPeriodicInterval
    ) {
        self.periodicInterval = periodicInterval
        self.windowProvider = windowProvider
        self.isMaintenanceRunning = isMaintenanceRunning
        self.sleep = sleep
        self.onRemoved = onRemoved
    }

    isolated deinit {
        periodicTask?.cancel()
        if let notificationCenter {
            observers.forEach(notificationCenter.removeObserver)
        }
        observers.removeAll()
    }

    /// Wires the sweeper to the meeting session. `contextProvider` returns nil
    /// while it isn't safe to decide (see `MeetingDontKeepAudioContext`);
    /// `sweep` prunes the capture library with that context.
    func install(
        contextProvider: @escaping @MainActor () -> MeetingDontKeepAudioContext?,
        sweep: @escaping Sweep,
        notificationCenter: NotificationCenter = .default
    ) {
        self.contextProvider = contextProvider
        self.sweep = sweep
        if let previousCenter = self.notificationCenter {
            observers.forEach(previousCenter.removeObserver)
        } else {
            observers.forEach(notificationCenter.removeObserver)
        }
        self.notificationCenter = notificationCenter
        observers = [
            notificationCenter.addObserver(
                forName: .speakerReviewAnswersDidChange, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.requestSweep() }
            }
        ]
        periodicTask?.cancel()
        if let periodicInterval {
            let sleep = self.sleep
            periodicTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    await sleep(periodicInterval)
                    guard !Task.isCancelled else { return }
                    self?.requestSweep(after: 0)
                }
            }
        }
        requestSweep()
    }

    /// A short wait lets the write that prompted this (a review's save, the
    /// post-save restyle) land first and folds bursts into one sweep.
    func requestSweep(after delay: TimeInterval = 2) {
        guard contextProvider != nil, sweep != nil, windowProvider().deletesOnceDone else { return }
        let sleep = self.sleep
        Task { @MainActor [weak self] in
            await sleep(delay)
            await self?.runSweep()
        }
    }

    /// A review's answers are written after the review closes; check once soon
    /// and once more later so a slow write isn't left for the fallback.
    func requestSweepAfterReviewChange() {
        requestSweep()
        requestSweep(after: 20)
    }

    private func runSweep() async {
        guard !isSweeping else {
            sweepAgain = true
            return
        }
        guard windowProvider().deletesOnceDone, let sweep else { return }
        guard !isMaintenanceRunning() else {
            guard !busyRetryPending else { return }
            busyRetryPending = true
            let sleep = self.sleep
            Task { @MainActor [weak self] in
                await sleep(Self.busyRetryDelay)
                self?.busyRetryPending = false
                await self?.runSweep()
            }
            return
        }
        isSweeping = true
        let removed = await sweep(contextProvider?())
        isSweeping = false
        completedSweeps += 1
        if removed > 0 { onRemoved(removed) }
        if sweepAgain {
            sweepAgain = false
            await runSweep()
        }
    }
}
