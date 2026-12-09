// EventReporter.swift
// Centralized event tracking — structured JSONL for local diagnostics + optional Sentry forwarding.
//
// Design: @MainActor singleton + actor-based file writer (same pattern as AppLogSink).
// Fire-and-forget via Task.detached — capture() never blocks the caller.

import Foundation

// MARK: - EventReporter Singleton

@MainActor
final class EventReporter {
    static let shared = EventReporter()

    private let writer = EventFileWriter()
    private var engineStateSummary: (() -> [String: String])?
    private let pendingAppendTasks = PendingAppendTaskTracker()
    /// Tail of the append chain: each task sanitizes off main in parallel,
    /// then waits for the one before it, so lines land in capture order and an
    /// error's flush covers every info event captured before it.
    private var lastAppendTask: Task<Void, Never>?

    private let appVersion: String = {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }()

    private let osVersion: String = {
        ProcessInfo.processInfo.operatingSystemVersionString
    }()

    private let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private init() {}

    /// Register a closure that provides live engine state for context enrichment.
    /// Called by TranscriptedAppState.initialize() after all engines are wired.
    func setEngineStateSummary(_ provider: @escaping () -> [String: String]) {
        engineStateSummary = provider
    }

    /// Capture an event. Fire-and-forget — never blocks the caller.
    /// `forwardToSentry: false` keeps an allowlisted `.error` out of Sentry
    /// for this one call; everything else (local log, reliability packet,
    /// `reliability_failure_observed`) is unchanged.
    func capture(
        level: EventLevel,
        engine: String,
        event: String,
        message: String,
        context: [String: String]? = nil,
        forwardToSentry: Bool = true
    ) {
        let plan = ObservabilityEventCapturePlan.make(
            level: level,
            engine: engine,
            event: event,
            message: message,
            context: context,
            engineState: engineStateSummary?(),
            infoDictionary: Bundle.main.infoDictionary,
            timestamp: isoFormatter.string(from: Date()),
            appVersion: appVersion,
            osVersion: osVersion,
            forwardToSentry: forwardToSentry
        )
        let rawEntry = plan.entry

        let appendTaskID = pendingAppendTasks.reserveID()
        let tracker = pendingAppendTasks
        let previousAppend = lastAppendTask
        let appendTask = Task.detached(priority: .utility) { [writer, rawEntry, tracker] in
            let localEntry = LocalObservabilityPayloadSanitizer.sanitize(rawEntry)
            await previousAppend?.value
            await writer.append(localEntry)
            tracker.finish(id: appendTaskID)
        }
        pendingAppendTasks.attach(appendTask, id: appendTaskID)
        lastAppendTask = appendTask
        // Hand the recorder the raw entry, not `localEntry`. The recorder
        // positive-allowlists every key and text-redacts every value itself;
        // feeding it the substring-blanked copy shipped the literal
        // "[redacted-sensitive-value]" for `input_device_class` in support
        // bundles and blanked the `audio_gaps` / `device_switches` /
        // `system_file_present` inputs its outcome derivation reads, so the
        // `recovered` outcome and `system_stream_present=true` were unreachable.
        ReliabilityPacketRecorder.record(event: rawEntry)

        if let forwarded = plan.forwarded {
            AnalyticsReporter.track(forwarded.name, properties: forwarded.properties)
        }

        if let sentryPolicy = plan.sentryPolicy {
            // One canonical analytics counterpart for every allowlisted hard failure,
            // including low-level engine failures without a product lifecycle event.
            // Both sinks receive the exact same UUIDs and failure taxonomy.
            AnalyticsReporter.track("reliability_failure_observed", properties: plan.mergedContext)
            if plan.forwardsToSentry {
                CrashReporter.shared.captureObservabilityEvent(
                    level: level,
                    engine: sentryPolicy.engine,
                    event: sentryPolicy.event,
                    message: sentryPolicy.summary,
                    context: plan.mergedContext
                )
            }
        }
    }

    func flushLocalEventsForShutdown() async {
        await LocalEventShutdownFlush.run(
            flushEvents: {
                while true {
                    let tasks = self.pendingAppendTasks.drainSnapshot()
                    if tasks.isEmpty { break }
                    for task in tasks {
                        await task.value
                    }
                }
                await self.writer.flushForShutdown()
            },
            flushPackets: { await ReliabilityPacketRecorder.flushForShutdown() }
        )
    }
}

private final class PendingAppendTaskTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [Int: Task<Void, Never>?] = [:]
    private var nextID = 0

    func reserveID() -> Int {
        lock.withLock {
            let id = nextID
            nextID += 1
            tasks[id] = .some(nil)
            return id
        }
    }

    func attach(_ task: Task<Void, Never>, id: Int) {
        lock.withLock {
            if tasks.index(forKey: id) != nil {
                tasks[id] = .some(task)
            }
        }
    }

    func finish(id: Int) {
        lock.withLock {
            _ = tasks.removeValue(forKey: id)
        }
    }

    func drainSnapshot() -> [Task<Void, Never>] {
        lock.withLock {
            var snapshot: [Task<Void, Never>] = []
            snapshot.reserveCapacity(tasks.count)
            var keysToRemove: [Int] = []
            for (id, maybeTask) in tasks {
                if let task = maybeTask {
                    snapshot.append(task)
                    keysToRemove.append(id)
                }
            }
            for id in keysToRemove {
                tasks.removeValue(forKey: id)
            }
            return snapshot
        }
    }
}
