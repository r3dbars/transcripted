// CallSpeakerActivityRecorder.swift
// While a meeting records, polls the call app's meeting window and folds
// what it shows into `CallSpeakerActivity` for the pipeline.
//
// - Cadence (unverified): every 1 s while the call shows a
//   roster, every 3 s otherwise. Three empty polls in a row drop the roster
//   back to the slow cadence.
// - Each poll is timestamped at the midpoint of its read.
// - The read and the parse run off the main actor; only folding the snapshot
//   (a few dictionary writes) runs here.
// - Polls never overlap: the loop awaits each read before scheduling the next.
// - With the preference off, Accessibility not trusted, or no supported app
//   running, it re-checks every 5 s and reads nothing.
// - Time comes from an injected clock, so tests run on virtual time.
//
// Privacy: names stay in memory and go only to the pipeline. The run summary
// carries counts and status enums only.

import CoreAudio
import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

/// What one read of the supported apps found.
struct CallSpeakerReadResult: Sendable {
    enum Completeness: Sendable, Equatable {
        case complete
        case incomplete
    }

    /// False when no supported call app (or browser) is running.
    var supportedAppRunning: Bool
    var windows: [CallSpeakerWindowRead]
    /// Incomplete scans may have omitted another call. Never name from them.
    var completeness: Completeness
    /// Captured around the actual serialized AX scan, not caller scheduling,
    /// application inventory, parsing, or delivery back to the main actor.
    var timing: CallSpeakerReadTiming? = nil
    /// Why windows were cut short or the scan stopped early. Codes only.
    var diagnostics = CallSpeakerScanDiagnostics()

    static let nothingRunning = CallSpeakerReadResult(supportedAppRunning: false, windows: [], completeness: .complete)
}

/// Reads the meeting windows of the running call apps. `session` changes
/// once per recording, so per-recording setup (Chromium's
/// `AXManualAccessibility`) happens once per app per recording.
protocol CallSpeakerWindowReading: Sendable {
    func read(session: UUID) async -> CallSpeakerReadResult
}

/// Time for the poll loop. Production reads the real clock; tests install a
/// virtual one whose sleeps only move its own time.
struct CallSpeakerPollClock: Sendable {
    var now: @Sendable () -> ContinuousClock.Instant
    var sleep: @Sendable (Duration) async throws -> Void

    static let live = CallSpeakerPollClock(
        now: { ContinuousClock.now },
        sleep: { try await Task.sleep(for: $0) }
    )
}

/// Counts from one recording, safe to log.
struct CallSpeakerRecorderSummary: Equatable, Sendable {
    var polls = 0
    var gatedChecks = 0
    var statusCounts: [CallSpeakerSnapshot.Status: Int] = [:]
    var intervalCount = 0
    var rosterCount = 0
    var sawSpeakingIndicator = false
    /// AX error codes and limits behind truncated windows, incomplete scans
    /// and skipped elements, summed over the recording.
    var scanDiagnostics = CallSpeakerScanDiagnostics()
    /// Counted polls (past the timing guard) whose read found a
    /// meeting-titled window of each app kind, tiles or not; one count per
    /// kind per poll.
    var meetingWindowPolls: [CallSpeakerApp: Int] = [:]
    /// Counted polls whose snapshot showed tiles (`speakingIndicator` or
    /// `rosterOnly`), by the snapshot's app.
    var tilePolls: [CallSpeakerApp: Int] = [:]
    /// Loop checks that found the setting on / off.
    var preferenceOnChecks = 0
    var preferenceOffChecks = 0
    /// Loop checks that found Accessibility granted / not granted. The
    /// reader checks again itself; a revocation between the two reads as a
    /// `noAppChecks` re-check.
    var trustedChecks = 0
    var untrustedChecks = 0
    /// Re-checks with no supported call app or browser running.
    var noAppChecks = 0
}

@MainActor
final class CallSpeakerActivityRecorder {
    /// Poll cadence while the call shows a roster.
    static let rosterPollInterval: Double = 1.0
    /// Poll cadence while it doesn't.
    static let idlePollInterval: Double = 3.0
    /// Re-check cadence while reading is off (setting, Accessibility, no app).
    static let gatedRecheckInterval: Double = 5
    /// Empty polls in a row that drop the current roster.
    static let emptyPollsToClearRoster = 3
    /// HAL host-clock ticks per second (same clock as the AX read timing).
    private static let hostTicksPerSecond = AudioGetHostClockFrequency()

    struct Environment {
        var isEnabled: @MainActor () -> Bool
        var isAccessibilityTrusted: @Sendable () -> Bool
        var reader: CallSpeakerWindowReading
        var clock: CallSpeakerPollClock
    }

    private let environment: Environment
    private var task: Task<Void, Never>?
    private var session: UUID?
    private var origin: ContinuousClock.Instant?
    private var originHostTime: UInt64 = 0
    private var accumulator = CallSpeakerActivityAccumulator()
    private var gatedChecks = 0
    private var hasCurrentRoster = false
    private var consecutiveEmptyPolls = 0
    private var scanDiagnostics = CallSpeakerScanDiagnostics()
    private var meetingWindowPolls: [CallSpeakerApp: Int] = [:]
    private var tilePolls: [CallSpeakerApp: Int] = [:]
    private var preferenceOnChecks = 0
    private var preferenceOffChecks = 0
    private var trustedChecks = 0
    private var untrustedChecks = 0
    private var noAppChecks = 0

    /// The recording being watched (the key the pipeline asks with).
    private(set) var recordingStartedAt: Date?
    private(set) var lastSummary: CallSpeakerRecorderSummary?

    var isRunning: Bool { task != nil }

    init(environment: Environment) {
        self.environment = environment
    }

    isolated deinit {
        task?.cancel()
    }

    func start(recordingStartedAt: Date) {
        if task != nil { _ = stop() }
        let session = UUID()
        self.session = session
        self.recordingStartedAt = recordingStartedAt
        origin = environment.clock.now()
        originHostTime = AudioGetCurrentHostTime()
        accumulator = CallSpeakerActivityAccumulator()
        gatedChecks = 0
        hasCurrentRoster = false
        consecutiveEmptyPolls = 0
        scanDiagnostics = CallSpeakerScanDiagnostics()
        meetingWindowPolls = [:]
        tilePolls = [:]
        preferenceOnChecks = 0
        preferenceOffChecks = 0
        trustedChecks = 0
        untrustedChecks = 0
        noAppChecks = 0
        task = Task { [weak self] in
            await self?.run(session: session)
        }
    }

    /// Stops polling and returns what was seen, or nil when nothing was.
    func stop() -> CallSpeakerObservedActivity? {
        guard let task else { return nil }
        task.cancel()
        self.task = nil
        session = nil
        let activity = accumulator.finished()
        lastSummary = CallSpeakerRecorderSummary(
            polls: accumulator.pollCount,
            gatedChecks: gatedChecks,
            statusCounts: accumulator.statusCounts,
            intervalCount: activity.intervals.count,
            rosterCount: activity.rosterNames.count,
            sawSpeakingIndicator: activity.sawSpeakingIndicator,
            scanDiagnostics: scanDiagnostics,
            meetingWindowPolls: meetingWindowPolls,
            tilePolls: tilePolls,
            preferenceOnChecks: preferenceOnChecks,
            preferenceOffChecks: preferenceOffChecks,
            trustedChecks: trustedChecks,
            untrustedChecks: untrustedChecks,
            noAppChecks: noAppChecks
        )
        accumulator = CallSpeakerActivityAccumulator()
        guard !activity.isEmpty || activity.sawSpeakingIndicator || !activity.selfNames.isEmpty else { return nil }
        return CallSpeakerObservedActivity(
            originHostTime: originHostTime,
            ticksPerSecond: Self.hostTicksPerSecond,
            relativeActivity: activity
        )
    }

    private func elapsed() -> Double {
        guard let origin else { return 0 }
        let parts = (environment.clock.now() - origin).components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    private func isCurrent(_ session: UUID) -> Bool {
        !Task.isCancelled && self.session == session
    }

    private func sleep(seconds: Double) async -> Bool {
        guard seconds > 0 else { return true }
        do {
            try await environment.clock.sleep(.milliseconds(Int64((seconds * 1000).rounded(.up))))
            return true
        } catch {
            return false
        }
    }

    private func noteRoster(_ snapshot: CallSpeakerSnapshot) {
        if snapshot.roster.isEmpty && snapshot.selfNames.isEmpty {
            consecutiveEmptyPolls += 1
            if consecutiveEmptyPolls >= Self.emptyPollsToClearRoster { hasCurrentRoster = false }
        } else {
            consecutiveEmptyPolls = 0
            hasCurrentRoster = true
        }
    }

    private func run(session: UUID) async {
        while isCurrent(session) {
            // Read the preference on main, then run the Accessibility trust
            // check (and the AX read when both gates are open) off main so the
            // main thread never blocks on synchronous TCC calls during a call.
            let enabled = environment.isEnabled()
            let checkTrusted = environment.isAccessibilityTrusted
            let reader = environment.reader
            let readStart = elapsed()
            let poll = await Task.detached(priority: .utility) { () -> (Bool, Bool, CallSpeakerSnapshot, CallSpeakerReadTiming?, CallSpeakerScanDiagnostics, Set<CallSpeakerApp>) in
                let trusted = checkTrusted()
                guard enabled, trusted else {
                    return (trusted, false, .empty(.noWindow), nil, CallSpeakerScanDiagnostics(), [])
                }
                let read = await reader.read(session: session)
                guard read.supportedAppRunning else {
                    return (true, false, .empty(.noWindow), read.timing, read.diagnostics, [])
                }
                let matched = Set(read.windows.map(\.match.app))
                return (true, true, CallSpeakerSnapshotBuilder.build(read), read.timing, read.diagnostics, matched)
            }.value
            guard isCurrent(session) else { return }

            let trusted = poll.0
            if enabled { preferenceOnChecks += 1 } else { preferenceOffChecks += 1 }
            if trusted { trustedChecks += 1 } else { untrustedChecks += 1 }
            if !enabled || !trusted {
                gatedChecks += 1
                accumulator.pause()
                guard await sleep(seconds: Self.gatedRecheckInterval) else { return }
                continue
            }
            scanDiagnostics.merge(poll.4)

            guard poll.1 else {
                noAppChecks += 1
                accumulator.pause()
                guard await sleep(seconds: Self.gatedRecheckInterval) else { return }
                continue
            }
            guard let midpoint = poll.3?.midpoint, midpoint >= originHostTime,
                  Self.hostTicksPerSecond.isFinite,
                  Self.hostTicksPerSecond > 0 else {
                accumulator.pause()
                guard await sleep(seconds: Self.gatedRecheckInterval) else { return }
                continue
            }
            let observedSeconds = Double(midpoint - originHostTime) / Self.hostTicksPerSecond
            accumulator.add(poll.2, at: observedSeconds)
            for app in poll.5 { meetingWindowPolls[app, default: 0] += 1 }
            if let app = poll.2.app, poll.2.status == .speakingIndicator || poll.2.status == .rosterOnly {
                tilePolls[app, default: 0] += 1
            }
            noteRoster(poll.2)

            let interval = hasCurrentRoster ? Self.rosterPollInterval : Self.idlePollInterval
            guard await sleep(seconds: readStart + interval - elapsed()) else { return }
        }
    }
}

