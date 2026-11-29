// SecureKeyboardEntryMonitorCachingTests.swift
// Promises for Secure Keyboard Entry owner-name caching and off-main
// resolution (Sentry APPLE-MACOS-7F): unchanged polls must not re-query
// LaunchServices, owner/PID changes must get fresh names, and off-main
// lookups must coalesce and drop stale completions after reset or release.

import Foundation

@MainActor
func testSecureKeyboardEntryMonitorCaching() async {
    runSuite("The poll does not ask the namer again while the owner pid is unchanged") {
        let source = CachingFakeSecureInputSource(enabled: true, pid: 4242)
        let namer = CachingFakeSecureInputNamer(appNames: [4242: "Obsidian"])
        let monitor = SecureKeyboardEntryMonitor(source: source, namer: namer, selfProcessID: 1)
        var notices: [String?] = []
        monitor.onNoticeChange = { notices.append($0) }

        monitor.check(
            dictationUsesModifierKey: false,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "F8",
            now: 10
        )
        assertEqual(source.ownerLookups, 1, "first check reads the owner pid")
        assertEqual(namer.appLookups, 1, "first check resolves the display name")
        assertEqual(namer.processLookups, 1, "first check resolves the fallback process name")
        assertTrue(monitor.visibleNotice?.contains("Obsidian") == true, "notice names the holding app")

        for tick in 1...4 {
            monitor.check(
                dictationUsesModifierKey: false,
                dictationShortcutsEnabled: true,
                dictationKeyDisplay: "F8",
                now: 10 + Double(tick) * 2.5,
                refreshOwner: true
            )
        }

        assertEqual(source.ownerLookups, 5, "each poll still checks whether the owner pid changed")
        assertEqual(namer.appLookups, 1, "unchanged owner pid must not re-query NSRunningApplication")
        assertEqual(namer.processLookups, 1, "unchanged owner pid must not redo process naming")
        assertEqual(notices.count, 1, "unchanged owner must not re-emit the notice")
    }

    runSuite("A new owner pid gets a fresh name on poll and caches afterward") {
        let source = CachingFakeSecureInputSource(enabled: true, pid: 4242)
        let namer = CachingFakeSecureInputNamer(
            appNames: [4242: "Obsidian", 5252: "Terminal"]
        )
        let monitor = SecureKeyboardEntryMonitor(source: source, namer: namer, selfProcessID: 1)

        monitor.check(
            dictationUsesModifierKey: false,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "F8",
            now: 10
        )
        assertTrue(monitor.visibleNotice?.contains("Obsidian") == true)
        assertEqual(namer.appLookups, 1)

        source.pid = 5252
        monitor.check(
            dictationUsesModifierKey: false,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "F8",
            now: 12.5,
            refreshOwner: true
        )
        assertTrue(monitor.visibleNotice?.contains("Terminal") == true, "new owner pid gets its fresh name")
        assertFalse(monitor.visibleNotice?.contains("Obsidian") == true, "old owner leaves the notice")
        assertEqual(namer.appLookups, 2, "owner pid change queries the namer once for the new pid")

        monitor.check(
            dictationUsesModifierKey: false,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "F8",
            now: 15.0,
            refreshOwner: true
        )
        assertEqual(namer.appLookups, 2, "subsequent poll on the new pid reuses its cached name")
    }

    runSuite("A recycled pid with a new process start time gets a fresh name") {
        let source = CachingFakeSecureInputSource(enabled: true, pid: 4242)
        let namer = CachingFakeSecureInputNamer(
            appNames: [4242: "Obsidian"],
            startTimes: [4242: SecureEventInputProcessStartTime(seconds: 1_000, microseconds: 1)]
        )
        let monitor = SecureKeyboardEntryMonitor(source: source, namer: namer, selfProcessID: 1)

        monitor.check(
            dictationUsesModifierKey: false,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "F8",
            now: 10
        )
        assertTrue(monitor.visibleNotice?.contains("Obsidian") == true)
        assertEqual(namer.appLookups, 1)

        namer.appNames[4242] = "Terminal"
        namer.startTimes[4242] = SecureEventInputProcessStartTime(seconds: 2_000, microseconds: 5)
        monitor.check(
            dictationUsesModifierKey: false,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "F8",
            now: 12.5,
            refreshOwner: true
        )
        assertEqual(namer.appLookups, 2, "a changed process start time invalidates the pid cache")
        assertTrue(monitor.visibleNotice?.contains("Terminal") == true, "notice updates to the new process name")
    }

    runSuite("A verified pid and start time reuses its cached display name across holds until reset") {
        let source = CachingFakeSecureInputSource(enabled: true, pid: 4242)
        let namer = CachingFakeSecureInputNamer(
            appNames: [4242: "Obsidian"],
            startTimes: [4242: SecureEventInputProcessStartTime(seconds: 1_000, microseconds: 42)]
        )
        let monitor = SecureKeyboardEntryMonitor(source: source, namer: namer, selfProcessID: 1)

        monitor.check(
            dictationUsesModifierKey: false,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "F8",
            now: 10
        )
        assertEqual(namer.appLookups, 1)

        source.enabled = false
        monitor.check(
            dictationUsesModifierKey: false,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "F8",
            now: 12
        )
        assertNil(monitor.visibleNotice)

        source.enabled = true
        monitor.check(
            dictationUsesModifierKey: false,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "F8",
            now: 14
        )
        assertEqual(source.ownerLookups, 2, "a new hold still checks the owner pid")
        assertEqual(namer.appLookups, 1, "same pid + start time reuses the cached display name")
        assertTrue(monitor.visibleNotice?.contains("Obsidian") == true)

        monitor.reset()
        monitor.check(
            dictationUsesModifierKey: false,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "F8",
            now: 16
        )
        assertEqual(namer.appLookups, 2, "reset clears the cross-hold name cache")
    }

    runSuite("Our own process holding Secure Keyboard Entry does not ask the namer") {
        let source = CachingFakeSecureInputSource(enabled: true, pid: 77)
        let namer = CachingFakeSecureInputNamer(appNames: [77: "Transcripted"])
        let monitor = SecureKeyboardEntryMonitor(source: source, namer: namer, selfProcessID: 77)

        monitor.check(
            dictationUsesModifierKey: false,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "F8",
            now: 10,
            refreshOwner: true
        )
        assertNil(monitor.visibleNotice)
        assertEqual(namer.appLookups, 0, "self-held secure input must not query LaunchServices")
        assertEqual(namer.processLookups, 0, "self-held secure input must not query proc_name")
    }

    await runSuite("Off-main async name resolution never calls the sync namer and caches unchanged polls") {
        let source = CachingFakeSecureInputSource(enabled: true, pid: 4242)
        let namer = CachingFakeSecureInputNamer(
            startTimes: [
                4242: SecureEventInputProcessStartTime(seconds: 500, microseconds: 1),
                5252: SecureEventInputProcessStartTime(seconds: 600, microseconds: 2),
            ]
        )
        let asyncNamer = ImmediateAsyncOwnerNamer(names: [4242: "Obsidian", 5252: "Terminal"])
        let monitor = SecureKeyboardEntryMonitor(
            source: source,
            namer: namer,
            asyncNameResolver: { pid in await asyncNamer.resolve(pid) },
            selfProcessID: 1
        )

        monitor.check(
            dictationUsesModifierKey: false,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "F8",
            now: 10
        )
        await monitor.waitForPendingNameLookup()

        assertEqual(namer.appLookups, 0, "async mode must never call sync NSRunningApplication lookup")
        assertEqual(namer.processLookups, 0, "async mode must never call sync proc_name lookup")
        assertEqual(await asyncNamer.lookupCount(), 1, "first observation resolves once off-main")
        assertTrue(monitor.visibleNotice?.contains("Obsidian") == true)

        for tick in 1...3 {
            monitor.check(
                dictationUsesModifierKey: false,
                dictationShortcutsEnabled: true,
                dictationKeyDisplay: "F8",
                now: 10 + Double(tick) * 2.5,
                refreshOwner: true
            )
            await monitor.waitForPendingNameLookup()
        }
        assertEqual(await asyncNamer.lookupCount(), 1, "unchanged owner pid must not re-run async lookup")

        source.pid = 5252
        monitor.check(
            dictationUsesModifierKey: false,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "F8",
            now: 20,
            refreshOwner: true
        )
        await monitor.waitForPendingNameLookup()
        assertEqual(await asyncNamer.lookupCount(), 2, "new owner pid resolves once off-main")
        assertTrue(monitor.visibleNotice?.contains("Terminal") == true)
    }

    await runSuite("In-flight async lookups coalesce repeated polls and drop stale completions on reset") {
        let source = CachingFakeSecureInputSource(enabled: true, pid: 4242)
        let namer = CachingFakeSecureInputNamer(
            startTimes: [4242: SecureEventInputProcessStartTime(seconds: 700, microseconds: 1)]
        )
        let gate = GatedAsyncOwnerNamer()
        let monitor = SecureKeyboardEntryMonitor(
            source: source,
            namer: namer,
            asyncNameResolver: { pid in await gate.resolve(pid) },
            selfProcessID: 1
        )
        var notices: [String?] = []
        var logs: [SecureKeyboardEntryLogEvent] = []
        monitor.onNoticeChange = { notices.append($0) }
        monitor.onLog = { logs.append($0) }

        monitor.check(
            dictationUsesModifierKey: false,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "F8",
            now: 10
        )
        await gate.waitUntilStarted(count: 1)

        // Two more polls arrive while the first LaunchServices reply is still stalled.
        monitor.check(
            dictationUsesModifierKey: false,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "F8",
            now: 12.5,
            refreshOwner: true
        )
        monitor.check(
            dictationUsesModifierKey: false,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "F8",
            now: 15.0,
            refreshOwner: true
        )
        assertEqual(await gate.startedCount(), 1, "repeated polls for the same in-flight owner must coalesce")

        // Watch stops before the slow reply comes back.
        monitor.reset()
        await gate.resumeAll(with: "Obsidian")
        await monitor.waitForPendingNameLookup()

        assertNil(monitor.visibleNotice, "a completion after reset must not publish a notice")
        assertTrue(notices.isEmpty, "reset while idle must not emit a late notice")
        assertTrue(logs.isEmpty, "a completion after reset must not log")
    }

    await runSuite("Secure Keyboard Entry turning off while an async lookup is in flight shows no ghost notice") {
        let source = CachingFakeSecureInputSource(enabled: true, pid: 4242)
        let namer = CachingFakeSecureInputNamer()
        let gate = GatedAsyncOwnerNamer()
        let monitor = SecureKeyboardEntryMonitor(
            source: source,
            namer: namer,
            asyncNameResolver: { pid in await gate.resolve(pid) },
            selfProcessID: 1
        )

        monitor.check(
            dictationUsesModifierKey: false,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "F8",
            now: 10
        )
        await gate.waitUntilStarted(count: 1)

        source.enabled = false
        await gate.resumeAll(with: "Obsidian")
        await monitor.waitForPendingNameLookup()

        assertNil(monitor.visibleNotice, "must not flash a notice once secure input has already released")
    }

    await runSuite("Shortcut changes while an async lookup is in flight apply when the name lands") {
        let source = CachingFakeSecureInputSource(enabled: true, pid: 4242)
        let namer = CachingFakeSecureInputNamer()
        let gate = GatedAsyncOwnerNamer()
        let monitor = SecureKeyboardEntryMonitor(
            source: source,
            namer: namer,
            asyncNameResolver: { pid in await gate.resolve(pid) },
            selfProcessID: 1
        )

        monitor.check(
            dictationUsesModifierKey: false,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "F8",
            now: 10
        )
        await gate.waitUntilStarted(count: 1)

        // Rebind to F7 while the lookup is still pending.
        monitor.check(
            dictationUsesModifierKey: false,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "F7",
            now: 11
        )
        await gate.resumeAll(with: "Obsidian")
        await monitor.waitForPendingNameLookup()

        assertTrue(monitor.visibleNotice?.contains("F7") == true, "notice must use the latest shortcut binding")
        assertFalse(monitor.visibleNotice?.contains("F8") == true, "stale shortcut binding must not appear")
        assertTrue(monitor.visibleNotice?.contains("Obsidian") == true)
    }

    await runSuite("Switching to a modifier-only shortcut while an async lookup is in flight drops the notice") {
        let source = CachingFakeSecureInputSource(enabled: true, pid: 4242)
        let namer = CachingFakeSecureInputNamer()
        let gate = GatedAsyncOwnerNamer()
        let monitor = SecureKeyboardEntryMonitor(
            source: source,
            namer: namer,
            asyncNameResolver: { pid in await gate.resolve(pid) },
            selfProcessID: 1
        )

        monitor.check(
            dictationUsesModifierKey: false,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "F8",
            now: 10
        )
        await gate.waitUntilStarted(count: 1)

        monitor.check(
            dictationUsesModifierKey: true,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "Right Option",
            meetingKeyDisplay: nil,
            now: 11
        )
        await gate.resumeAll(with: "Obsidian")
        await monitor.waitForPendingNameLookup()

        assertNil(monitor.visibleNotice, "modifier-only bindings must stay quiet when the cancelled lookup returns")
    }

    await runSuite("An unresolved async lookup retries on poll and fills in the owner name") {
        let source = CachingFakeSecureInputSource(enabled: true, pid: 4242)
        let namer = CachingFakeSecureInputNamer()
        let asyncNamer = ImmediateAsyncOwnerNamer(names: [:])
        let monitor = SecureKeyboardEntryMonitor(
            source: source,
            namer: namer,
            asyncNameResolver: { pid in await asyncNamer.resolve(pid) },
            selfProcessID: 1
        )

        monitor.check(
            dictationUsesModifierKey: false,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "F8",
            now: 10
        )
        await monitor.waitForPendingNameLookup()
        assertTrue(
            monitor.visibleNotice?.contains(SecureKeyboardEntryWarningPolicy.unknownOwnerDisplayName) == true,
            "missing name falls back to Another app"
        )
        assertEqual(await asyncNamer.lookupCount(), 1)

        await asyncNamer.setName("Obsidian", for: 4242)
        monitor.check(
            dictationUsesModifierKey: false,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "F8",
            now: 11
        )
        await monitor.waitForPendingNameLookup()
        assertEqual(await asyncNamer.lookupCount(), 1, "non-refresh check keeps cached unresolved hold")

        monitor.check(
            dictationUsesModifierKey: false,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "F8",
            now: 12.5,
            refreshOwner: true
        )
        await monitor.waitForPendingNameLookup()
        assertEqual(await asyncNamer.lookupCount(), 2, "poll retries unresolved owner name")
        assertTrue(monitor.visibleNotice?.contains("Obsidian") == true, "resolved name updates the notice")

        monitor.check(
            dictationUsesModifierKey: false,
            dictationShortcutsEnabled: true,
            dictationKeyDisplay: "F8",
            now: 15.0,
            refreshOwner: true
        )
        await monitor.waitForPendingNameLookup()
        assertEqual(await asyncNamer.lookupCount(), 2, "once resolved, later polls reuse the cached name")
    }

    runSuite("Live process start time lookup returns a stable timestamp for this process and nil for invalid pids") {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let first = LiveSecureEventInputProcessNamer.readProcessStartTime(forProcessID: currentPID)
        let second = LiveSecureEventInputProcessNamer.readProcessStartTime(forProcessID: currentPID)
        assertNotNil(first, "the running test process must have a readable start timestamp")
        assertEqual(first, second, "the same process must report the same start timestamp across polls")
        assertNil(LiveSecureEventInputProcessNamer.readProcessStartTime(forProcessID: 0), "pid 0 is invalid")
        assertNil(LiveSecureEventInputProcessNamer.readProcessStartTime(forProcessID: -1), "negative pid is invalid")
    }
}

private final class CachingFakeSecureInputSource: SecureEventInputReading {
    var enabled: Bool
    var pid: Int32?
    var enabledLookups = 0
    var ownerLookups = 0

    init(enabled: Bool = false, pid: Int32? = nil) {
        self.enabled = enabled
        self.pid = pid
    }

    func isEnabled() -> Bool {
        enabledLookups += 1
        return enabled
    }

    func ownerProcessID() -> Int32? {
        ownerLookups += 1
        return pid
    }
}

private final class CachingFakeSecureInputNamer: SecureEventInputProcessNaming {
    var appNames: [Int32: String]
    var processNames: [Int32: String]
    var startTimes: [Int32: SecureEventInputProcessStartTime]
    var appLookups = 0
    var processLookups = 0

    init(
        appNames: [Int32: String] = [:],
        processNames: [Int32: String] = [:],
        startTimes: [Int32: SecureEventInputProcessStartTime] = [:]
    ) {
        self.appNames = appNames
        self.processNames = processNames
        self.startTimes = startTimes
    }

    func runningApplicationDisplayName(forProcessID pid: Int32) -> String? {
        appLookups += 1
        return appNames[pid]
    }

    func processName(forProcessID pid: Int32) -> String? {
        processLookups += 1
        return processNames[pid]
    }

    func processStartTime(forProcessID pid: Int32) -> SecureEventInputProcessStartTime? {
        startTimes[pid]
    }
}

private actor ImmediateAsyncOwnerNamer {
    private var names: [Int32: String]
    private var lookups = 0

    init(names: [Int32: String]) {
        self.names = names
    }

    func resolve(_ pid: Int32) -> String? {
        lookups += 1
        return names[pid]
    }

    func setName(_ name: String?, for pid: Int32) {
        names[pid] = name
    }

    func lookupCount() -> Int {
        lookups
    }
}

private actor GatedAsyncOwnerNamer {
    private var started = 0
    private var pending: [CheckedContinuation<String?, Never>] = []
    private var startWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func resolve(_ pid: Int32) async -> String? {
        _ = pid
        started += 1
        notifyStartWaiters()
        return await withCheckedContinuation { continuation in
            pending.append(continuation)
        }
    }

    func waitUntilStarted(count: Int) async {
        if started >= count { return }
        await withCheckedContinuation { continuation in
            startWaiters.append((count, continuation))
        }
    }

    func startedCount() -> Int {
        started
    }

    func resumeAll(with value: String?) {
        let continuations = pending
        pending.removeAll()
        for continuation in continuations {
            continuation.resume(returning: value)
        }
    }

    private func notifyStartWaiters() {
        var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in startWaiters {
            if started >= waiter.target {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        startWaiters = remaining
    }
}
