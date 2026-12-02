import CryptoKit
import Foundation

/// Titles and summaries is on unless someone turned it off, and the download
/// nobody asked for holds back where a requested one wouldn't.
@MainActor
func testMeetingTitlesDefault() async {
    runSuite("It starts on only where the Mac can carry it and nobody said no") {
        typealias Default = MeetingTitlesDefault
        let gigabyte: UInt64 = 1_073_741_824
        assertTrue(Default.isOn(physicalMemoryBytes: 16 * gigabyte, offerDismissed: false, isAutomatedLaunch: false))
        assertTrue(Default.isOn(physicalMemoryBytes: 64 * gigabyte, offerDismissed: false, isAutomatedLaunch: false))
        assertFalse(Default.isOn(physicalMemoryBytes: 8 * gigabyte, offerDismissed: false, isAutomatedLaunch: false),
                    "the helper holds about 3.5 GB: on a small Mac it stays an offer")
        assertFalse(Default.isOn(physicalMemoryBytes: 32 * gigabyte, offerDismissed: true, isAutomatedLaunch: false),
                    "someone who dismissed the offer already said no")
        assertFalse(Default.isOn(physicalMemoryBytes: 32 * gigabyte, offerDismissed: false, isAutomatedLaunch: true),
                    "a harness launch never downloads 3.1 GB")
    }

    runSuite("Harness, lab and container launches all count as not a person's own") {
        typealias Default = MeetingTitlesDefault
        assertFalse(Default.isAutomatedLaunch(environment: [:]))
        assertTrue(Default.isAutomatedLaunch(environment: ["TRANSCRIPTED_AUTOMATED_HARNESS": "1"]))
        assertTrue(Default.isAutomatedLaunch(environment: ["TRANSCRIPTED_LAB_CONTROL_DIR": "/tmp/lab"]),
                   "the labs launch without the harness flag and record meetings")
        assertTrue(Default.isAutomatedLaunch(environment: ["TRANSCRIPTED_CONTAINER_DIR": "/tmp/container"]))
        assertFalse(Default.isAutomatedLaunch(environment: ["TRANSCRIPTED_CONTAINER_DIR": ""]))
    }

    runSuite("The switch's saved choice always beats the default") {
        let suite = "meeting-titles-default-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        assertNil(MeetingTitlesPreferences.storedChoice(userDefaults: defaults))
        assertTrue(MeetingTitlesPreferences.isEnabled(userDefaults: defaults, onByDefault: true))
        assertFalse(MeetingTitlesPreferences.isEnabled(userDefaults: defaults, onByDefault: false))
        MeetingTitlesPreferences.setEnabled(false, userDefaults: defaults)
        assertFalse(MeetingTitlesPreferences.isEnabled(userDefaults: defaults, onByDefault: true), "turned off stays off")
        MeetingTitlesPreferences.setEnabled(true, userDefaults: defaults)
        assertTrue(MeetingTitlesPreferences.isEnabled(userDefaults: defaults, onByDefault: false), "turned on stays on")
    }

    runSuite("An automatic download waits for a meeting and for room to spare") {
        typealias Default = MeetingTitlesDefault
        let remaining: Int64 = 3_000_000_000
        assertEqual(Default.holdBeforeDownload(hasMeeting: false, freeBytes: nil, remainingBytes: remaining), .firstMeeting)
        assertEqual(
            Default.holdBeforeDownload(hasMeeting: true, freeBytes: remaining + Default.diskHeadroomBytes - 1, remainingBytes: remaining),
            .diskSpace, "it would leave less than the headroom free"
        )
        assertNil(Default.holdBeforeDownload(hasMeeting: true, freeBytes: remaining + Default.diskHeadroomBytes, remainingBytes: remaining))
        assertNil(Default.holdBeforeDownload(hasMeeting: true, freeBytes: nil, remainingBytes: remaining),
                  "a volume that won't say how much is free holds nothing")
    }

    await runSuite("On by default with no meeting yet: nothing downloads until the first one is saved, and that meeting gets its title") {
        let fixture = DefaultFixture()
        defer { fixture.tearDown() }
        let controller = fixture.controller
        assertTrue(controller.isEnabled, "on without anyone touching the switch")
        controller.launch()
        await controller.waitForDownload()
        assertEqual(controller.modelStatus, .waiting(.firstMeeting))
        assertEqual(fixture.fetcher.requests, [], "no meeting, no download")

        // "Weekly thing" isn't a title the file alone shows the app made,
        // so only the evidence the save carried lets the model replace it.
        let first = fixture.meeting("first.md", title: "Weekly thing")
        controller.noteSavedMeeting(at: first, title: "Weekly thing", titleWasGenerated: true, origin: .recording)
        await controller.waitForDownload()
        assertEqual(controller.modelStatus, .ready)
        assertEqual(fixture.fetcher.requests, [.avoidingCostly],
                    "the automatic download refuses hotspot and Low Data Mode networks")
        await controller.waitUntilIdle()
        assertEqual(fixture.values(first)["ai_title"], "Vendor contract renewal",
                    "the meeting saved while the model came down keeps what its save knew")
    }

    await runSuite("On a hotspot the automatic download waits, and Download now uses the hotspot anyway") {
        let fixture = DefaultFixture(onlyCostlyNetwork: true)
        defer { fixture.tearDown() }
        let controller = fixture.controller
        fixture.meeting("a.md", title: "Meeting with Priya")
        controller.launch()
        await controller.waitForDownload()
        assertEqual(controller.modelStatus, .waiting(.costlyNetwork))
        assertFalse(fixture.store.isInstalled)

        assertNil(MeetingTitlesPreferences.storedChoice(userDefaults: fixture.defaults))
        controller.retry()
        await controller.waitForDownload()
        assertEqual(controller.modelStatus, .ready)
        assertEqual(fixture.fetcher.requests.last, .anyNetwork)
        assertEqual(MeetingTitlesPreferences.storedChoice(userDefaults: fixture.defaults), true,
                    "asking for the download is a choice: the next launch finishes it the same way")
    }

    await runSuite("Download now takes over from an automatic try that is still going") {
        let fixture = DefaultFixture(stallsAutomaticRequests: true)
        defer { fixture.tearDown() }
        let controller = fixture.controller
        fixture.meeting("a.md", title: "Meeting with Priya")
        controller.launch()
        for _ in 0..<2_000 where fixture.fetcher.requests.isEmpty { try? await Task.sleep(for: .milliseconds(2)) }
        assertEqual(fixture.fetcher.requests, [.avoidingCostly])
        assertEqual(controller.modelStatus, .waiting(.checking), "nothing shows as downloading before bytes arrive")

        controller.retry()
        assertEqual(controller.modelStatus, .downloading(received: 0, total: Int64(DefaultFixture.modelBytes.count)),
                    "someone asked: it says so at once")
        await controller.waitForDownload()
        assertEqual(controller.modelStatus, .ready)
        assertEqual(fixture.fetcher.requests, [.avoidingCostly, .anyNetwork])
    }

    await runSuite("A meeting that arrives without a save still counts as the first one") {
        let fixture = DefaultFixture()
        defer { fixture.tearDown() }
        let controller = fixture.controller
        controller.launch()
        await controller.waitForDownload()
        assertEqual(controller.modelStatus, .waiting(.firstMeeting))
        fixture.meeting("dropped-in.md", title: "Meeting with Priya")
        controller.libraryChanged(ids: [])
        await controller.waitForDownload()
        assertEqual(controller.modelStatus, .ready)
    }

    await runSuite("Turning it off drops the meetings that were waiting for the model") {
        let fixture = DefaultFixture(onlyCostlyNetwork: true)
        defer { fixture.tearDown() }
        let controller = fixture.controller
        let saved = fixture.meeting("saved.md", title: "Weekly thing")
        controller.launch()
        await controller.waitForDownload()
        controller.noteSavedMeeting(at: saved, title: "Weekly thing", titleWasGenerated: true, origin: .recording)
        await controller.waitForDownload()
        assertEqual(controller.modelStatus, .waiting(.costlyNetwork))

        controller.setEnabled(false)
        controller.setEnabled(true)
        await controller.waitForDownload()
        await controller.waitUntilIdle()
        assertNotNil(fixture.values(saved)["ai_summary"], "turned back on: the rescan labels it")
        assertNil(fixture.values(saved)["ai_title"],
                  "but what the save knew about the title went when the switch went off, so the title is kept")
    }

    await runSuite("Back on an ordinary network, the next look picks the waiting download up") {
        let fixture = DefaultFixture(onlyCostlyNetwork: true)
        defer { fixture.tearDown() }
        let controller = fixture.controller
        fixture.meeting("a.md", title: "Meeting with Priya")
        controller.launch()
        await controller.waitForDownload()
        assertEqual(controller.modelStatus, .waiting(.costlyNetwork))

        fixture.fetcher.onlyCostlyNetwork = false
        controller.resumeWaitingDownload()
        await controller.waitForDownload()
        assertEqual(controller.modelStatus, .ready)
        assertEqual(fixture.fetcher.requests.last, .avoidingCostly,
                    "still an automatic download: it only went because the network changed")
    }

    await runSuite("With little room on the disk the automatic download waits; someone who asks gets it") {
        let fixture = DefaultFixture()
        defer { fixture.tearDown() }
        let controller = fixture.controller
        fixture.meeting("a.md", title: "Meeting with Priya")
        // Room for the model itself, not for the headroom on top.
        fixture.freeSpace.bytes = Int64(DefaultFixture.modelBytes.count) + 1_000
        controller.launch()
        await controller.waitForDownload()
        assertEqual(controller.modelStatus, .waiting(.diskSpace))
        assertEqual(fixture.fetcher.requests, [], "it never touched the network")

        controller.retry()
        await controller.waitForDownload()
        assertEqual(controller.modelStatus, .ready, "Download now needs only room for the model")
    }

    await runSuite("Offline, the automatic download waits quietly; one someone asked for says it stopped") {
        let fixture = DefaultFixture(offline: true)
        defer { fixture.tearDown() }
        let controller = fixture.controller
        fixture.meeting("a.md", title: "Meeting with Priya")
        controller.launch()
        await controller.waitForDownload()
        assertEqual(controller.modelStatus, .waiting(.offline))

        controller.retry()
        await controller.waitForDownload()
        assertEqual(controller.modelStatus, .failed(.offline))
    }

    await runSuite("Someone who turned it on themselves downloads at once on any network, as before") {
        let fixture = DefaultFixture(onByDefault: false, storedChoice: true, onlyCostlyNetwork: true)
        defer { fixture.tearDown() }
        let controller = fixture.controller
        fixture.freeSpace.bytes = Int64(DefaultFixture.modelBytes.count) + 1_000
        controller.launch()
        await controller.waitForDownload()
        assertEqual(controller.modelStatus, .ready, "no meeting, a hotspot and little room: it downloads all the same")
        assertEqual(fixture.fetcher.requests, [.anyNetwork])
    }

    await runSuite("Turned off stays off whatever the default says, and turning it off stops a waiting download") {
        let off = DefaultFixture(storedChoice: false)
        defer { off.tearDown() }
        off.meeting("a.md", title: "Meeting with Priya")
        assertFalse(off.controller.isEnabled)
        off.controller.launch()
        await off.controller.waitForDownload()
        assertEqual(off.controller.modelStatus, .notDownloaded)
        assertEqual(off.fetcher.requests, [])

        let waiting = DefaultFixture(onlyCostlyNetwork: true)
        defer { waiting.tearDown() }
        waiting.meeting("a.md", title: "Meeting with Priya")
        waiting.controller.launch()
        await waiting.controller.waitForDownload()
        assertEqual(waiting.controller.modelStatus, .waiting(.costlyNetwork))
        waiting.controller.setEnabled(false)
        assertEqual(waiting.controller.modelStatus, .notDownloaded)
        assertEqual(MeetingTitlesPreferences.storedChoice(userDefaults: waiting.defaults), false, "the choice is saved")
        let requests = waiting.fetcher.requests.count
        waiting.fetcher.onlyCostlyNetwork = false
        waiting.controller.resumeWaitingDownload()
        await waiting.controller.waitForDownload()
        assertEqual(waiting.fetcher.requests.count, requests, "off: nothing picks the download up again")
    }

    await runSuite("On battery the rescan of saved meetings waits; a just-saved meeting and a recheck of named files don't") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        func job(_ name: String) -> MeetingTitlesJob {
            let url = MeetingTitlesFixtures.writeMeeting(
                MeetingTitlesFixtures.meetingMarkdown(title: "Meeting with Priya and Marcus"), named: name, in: directory
            )
            return MeetingTitlesJob(transcriptURL: url, titleRule: .fromFile)
        }
        let power = PowerSwitch()
        let clock = TitlesTestClock()
        let powerPoll: Duration = .seconds(7)
        let queue = MeetingTitlesQueue(host: FakeTitlesHost(), environment: .init(
            isEnabled: { true },
            isBusy: { false },
            sleep: { interval in
                // The queue asking again about power is the moment the Mac gets plugged in.
                if interval == powerPoll { power.plugIn() }
                await clock.sleep(interval)
            },
            now: { clock.now },
            holdsCatchUp: { power.isOnBattery },
            powerPollInterval: powerPoll
        ))
        var finished: [String] = []
        var activities: [MeetingTitlesQueue.Activity] = []
        queue.onJobFinished = { job, _ in
            finished.append("\(job.transcriptURL.lastPathComponent) on \(power.isOnBattery ? "battery" : "power")")
        }
        queue.onActivityChange = { activities.append($0) }
        queue.enqueueBackfill([job("old-1.md"), job("old-2.md"), job("old-3.md")], waitsForPower: true)
        queue.enqueue(job("fresh.md"))
        // A speaker was renamed in two meetings, one of them already in the rescan.
        queue.enqueueBackfill([job("old-2.md"), job("renamed-speaker.md")])
        await queue.waitUntilIdle()
        assertEqual(finished, [
            "fresh.md on battery",
            "old-2.md on battery",
            "renamed-speaker.md on battery",
            "old-1.md on power",
            "old-3.md on power",
        ])
        assertTrue(activities.contains(.waitingForPower), "the row can say why the old meetings are waiting")
    }

    await runSuite("A meeting saved while old ones wait for power doesn't wait for the next look at the battery") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        func job(_ name: String) -> MeetingTitlesJob {
            let url = MeetingTitlesFixtures.writeMeeting(
                MeetingTitlesFixtures.meetingMarkdown(title: "Meeting with Priya and Marcus"), named: name, in: directory
            )
            return MeetingTitlesJob(transcriptURL: url, titleRule: .fromFile)
        }
        let log = ChangeLog()
        let clock = TitlesTestClock()
        let powerPoll: Duration = .seconds(7)
        let queue = MeetingTitlesQueue(host: FakeTitlesHost(), environment: .init(
            isEnabled: { true },
            isBusy: { false },
            sleep: { interval in
                guard interval == powerPoll else {
                    await clock.sleep(interval)
                    return
                }
                log.append("waiting for power")
                // Stands in for the pause between looks: only being woken ends it early.
                try? await Task.sleep(for: .seconds(20))
                log.append(Task.isCancelled ? "woken" : "slept it out")
            },
            now: { clock.now },
            holdsCatchUp: { true },
            powerPollInterval: powerPoll
        ))
        queue.onJobFinished = { job, _ in log.append(job.transcriptURL.lastPathComponent) }
        queue.enqueueBackfill([job("old.md")], waitsForPower: true)
        for _ in 0..<2_000 where log.entries.isEmpty { try? await Task.sleep(for: .milliseconds(2)) }
        queue.enqueue(job("fresh.md"))
        for _ in 0..<2_000 where !log.entries.contains("fresh.md") { try? await Task.sleep(for: .milliseconds(2)) }
        assertEqual(Array(log.entries.prefix(3)), ["waiting for power", "woken", "fresh.md"])
        queue.cancelAll()
        await queue.waitUntilIdle()
        assertEqual(queue.pending.count, 0)
    }

    await runSuite("A rescan job a dictation stopped doesn't make a recheck of the same meeting wait for power") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = MeetingTitlesFixtures.writeMeeting(
            MeetingTitlesFixtures.meetingMarkdown(title: "Meeting with Priya and Marcus"), named: "a.md", in: directory
        )
        let job = MeetingTitlesJob(transcriptURL: url, titleRule: .fromFile)
        let mac = InterruptedMac()
        let engine = FakeTitlesEngine()
        engine.blockChat = true
        engine.onChatStarted = { mac.noteChatStarted() }
        let clock = TitlesTestClock()
        let powerPoll: Duration = .seconds(7)
        let queue = MeetingTitlesQueue(host: FakeTitlesHost(engine: engine), environment: .init(
            isEnabled: { true },
            isBusy: { mac.isBusy },
            sleep: { interval in
                // The busy poll: the dictation is over and the model answers again.
                if interval == .seconds(5), mac.endDictation() { engine.blockChat = false }
                if interval == powerPoll { mac.plugIn() }
                await clock.sleep(interval)
            },
            now: { clock.now },
            holdsCatchUp: { mac.isOnBattery },
            powerPollInterval: powerPoll
        ))
        var written: [String] = []
        queue.onJobFinished = { _, result in
            if result == .written { written.append(mac.isOnBattery ? "on battery" : "on power") }
        }
        // Plugged in, the rescan starts on the meeting.
        queue.enqueueBackfill([job], waitsForPower: true)
        for _ in 0..<2_000 where mac.chatStarts == 0 { try? await Task.sleep(for: .milliseconds(2)) }
        // Its speaker is renamed, the Mac is unplugged, and a dictation starts.
        queue.enqueueBackfill([job])
        mac.unplugAndDictate()
        queue.noteBusyStarted()
        await queue.waitUntilIdle()
        assertEqual(written, ["on battery"], "the recheck never waits for power, whatever the stopped job was")
    }

    await runSuite("The launch rescan is what waits for power") {
        let power = PowerSwitch()
        let fixture = DefaultFixture(installed: true, power: power)
        defer { fixture.tearDown() }
        let old = fixture.meeting("old.md", title: "Meeting with Priya and Marcus")
        fixture.controller.launch()
        await fixture.controller.waitUntilIdle()
        assertEqual(fixture.values(old)["ai_summary_version"], "1")
        assertEqual(fixture.changes.entries, ["old.md on power"], "it was labeled only once the Mac was plugged in")
    }

    runSuite("Catch-up holds on active input, Low Power Mode, and serious thermals, and bursts on 16 GB Macs") {
        let sixteenGB: UInt64 = 16 * 1_073_741_824
        let thirtyTwoGB: UInt64 = 32 * 1_073_741_824
        assertTrue(MeetingTitlesCatchUpPolicy.shouldHold(
            isOnBattery: false, isLowPowerMode: true, thermalState: .nominal, idleSeconds: 600, physicalMemoryBytes: thirtyTwoGB
        ), "Low Power Mode holds catch-up")
        assertTrue(MeetingTitlesCatchUpPolicy.shouldHold(
            isOnBattery: false, isLowPowerMode: false, thermalState: .serious, idleSeconds: 600, physicalMemoryBytes: thirtyTwoGB
        ), "serious thermal state holds catch-up")
        assertTrue(MeetingTitlesCatchUpPolicy.shouldHold(
            isOnBattery: false, isLowPowerMode: false, thermalState: .nominal, idleSeconds: 120, physicalMemoryBytes: sixteenGB
        ), "active 16 GB Mac (<3 min idle) holds catch-up")
        assertFalse(MeetingTitlesCatchUpPolicy.shouldHold(
            isOnBattery: false, isLowPowerMode: false, thermalState: .nominal, idleSeconds: 200, physicalMemoryBytes: sixteenGB
        ), "idle plugged-in 16 GB Mac allows catch-up")
        assertEqual(MeetingTitlesCatchUpPolicy.burstLimit(physicalMemoryBytes: sixteenGB), 5)
        assertEqual(MeetingTitlesCatchUpPolicy.burstLimit(physicalMemoryBytes: thirtyTwoGB), 10)
    }

    await runSuite("Historical catch-up stops the helper between bursts and cools down") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = (1...3).map { index -> MeetingTitlesJob in
            let url = MeetingTitlesFixtures.writeMeeting(
                MeetingTitlesFixtures.meetingMarkdown(title: "Meeting with Priya and Marcus"), named: "burst-\(index).md", in: directory
            )
            return MeetingTitlesJob(transcriptURL: url, titleRule: .fromFile)
        }
        let host = FakeTitlesHost()
        let clock = TitlesTestClock()
        let cooldown: Duration = .seconds(9)
        let cooldownLog = ChangeLog()
        let queue = MeetingTitlesQueue(host: host, environment: .init(
            isEnabled: { true },
            isBusy: { false },
            sleep: { interval in
                if interval == cooldown { cooldownLog.append("cooldown") }
                await clock.sleep(interval)
            },
            now: { clock.now },
            catchUpBurstLimit: 2,
            catchUpBurstCooldown: cooldown
        ))
        queue.enqueueBackfill(jobs, waitsForPower: true)
        await queue.waitUntilIdle()
        assertEqual(cooldownLog.entries.count, 1, "one cooldown after the first burst of 2 jobs")
        assertEqual(host.startCount, 3, "starts once per job on FakeTitlesHost")
        assertTrue(host.events.contains("stop"), "helper stops during burst cooldown")
    }

    runSuite("Repeated request failures back off per file stamp until the file changes") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = MeetingTitlesFixtures.writeMeeting(
            MeetingTitlesFixtures.meetingMarkdown(title: "Meeting with Priya and Marcus"), named: "failing.md", in: directory
        )
        let suite = "MeetingTitlesBackoffTest-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        MeetingTitlesFailureBackoff.recordFailure(url: url, defaults: defaults, now: now)
        assertEqual(MeetingTitlesController.backfillJobs(
            in: directory, failureBackoff: MeetingTitlesFailureBackoff.snapshot(defaults: defaults), now: now
        ).count, 1, "one failure still retries")
        MeetingTitlesFailureBackoff.recordFailure(url: url, defaults: defaults, now: now)
        assertEqual(MeetingTitlesController.backfillJobs(
            in: directory, failureBackoff: MeetingTitlesFailureBackoff.snapshot(defaults: defaults), now: now
        ).count, 0, "two consecutive failures back off for 24 h")
        assertEqual(MeetingTitlesController.backfillJobs(
            in: directory, failureBackoff: MeetingTitlesFailureBackoff.snapshot(defaults: defaults),
            now: now.addingTimeInterval(MeetingTitlesFailureBackoff.backoffDuration + 1)
        ).count, 1, "retries again once backoff expires")
    }
}

/// A Mac on battery until `plugIn`.
private final class PowerSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var battery = true
    var isOnBattery: Bool { lock.withLock { battery } }
    func plugIn() { lock.withLock { battery = false } }
}

/// A plugged-in Mac that gets unplugged as a dictation starts.
private final class InterruptedMac: @unchecked Sendable {
    private let lock = NSLock()
    private var battery = false
    private var busy = false
    private var chats = 0

    var isOnBattery: Bool { lock.withLock { battery } }
    var isBusy: Bool { lock.withLock { busy } }
    var chatStarts: Int { lock.withLock { chats } }

    func noteChatStarted() { lock.withLock { chats += 1 } }
    func unplugAndDictate() { lock.withLock { battery = true; busy = true } }
    func plugIn() { lock.withLock { battery = false } }

    /// True the one time this ends a dictation.
    func endDictation() -> Bool {
        lock.withLock {
            guard busy else { return false }
            busy = false
            return true
        }
    }
}

private final class FreeSpace: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64?
    var bytes: Int64? {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

private final class ChangeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    var entries: [String] { lock.withLock { items } }
    func append(_ entry: String) { lock.withLock { items.append(entry) } }
}

/// Which networks one request said it may use.
private enum NetworkUse: Equatable {
    case anyNetwork
    case avoidingCostly
}

/// Serves the model and records which networks each request allowed. With
/// `onlyCostlyNetwork` the only network is a hotspot: a request that refuses
/// expensive networks fails the way URLSession fails it.
private final class TitlesNetwork: PinnedModelFetching, @unchecked Sendable {
    private let body: Data
    private let lock = NSLock()
    private var seen: [NetworkUse] = []
    private var costlyOnly: Bool
    /// An automatic request never answers; only cancelling it ends it.
    private let stallsAutomatic: Bool

    init(body: Data, onlyCostlyNetwork: Bool, stallsAutomaticRequests: Bool = false) {
        self.body = body
        self.costlyOnly = onlyCostlyNetwork
        self.stallsAutomatic = stallsAutomaticRequests
    }

    var requests: [NetworkUse] { lock.withLock { seen } }
    var onlyCostlyNetwork: Bool {
        get { lock.withLock { costlyOnly } }
        set { lock.withLock { costlyOnly = newValue } }
    }

    func fetch(
        _ request: URLRequest,
        onResponse: @escaping @Sendable (Int, [String: String]) throws -> Void,
        onData: @escaping @Sendable (Data) throws -> Void
    ) async throws {
        let allowsCostly = request.allowsExpensiveNetworkAccess && request.allowsConstrainedNetworkAccess
        let refused: Bool = lock.withLock {
            seen.append(allowsCostly ? .anyNetwork : .avoidingCostly)
            return costlyOnly && !allowsCostly
        }
        if refused {
            throw URLError(.notConnectedToInternet, userInfo: [
                NSURLErrorNetworkUnavailableReasonKey: URLError.NetworkUnavailableReason.expensive.rawValue,
            ])
        }
        // Only being cancelled ends the stall early. The cap turns a
        // takeover that never comes into a failed check, not a hang.
        var waits = 0
        while stallsAutomatic, !allowsCostly {
            try await Task.sleep(for: .milliseconds(2))
            waits += 1
            if waits > 2_500 { throw URLError(.timedOut) }
        }
        try onResponse(200, [:])
        try onData(body)
    }
}

/// Always fails the way URLSession does with no connection.
private struct OfflineFetcher: PinnedModelFetching {
    func fetch(
        _ request: URLRequest,
        onResponse: @escaping @Sendable (Int, [String: String]) throws -> Void,
        onData: @escaping @Sendable (Data) throws -> Void
    ) async throws {
        throw URLError(.notConnectedToInternet)
    }
}

/// A titles controller over a tiny real model file, a fake network and a
/// fake helper. On by default unless told otherwise.
@MainActor
private final class DefaultFixture {
    static let modelBytes = Data("GGUF".utf8) + Data((0..<4_092).map { UInt8($0 % 199) })

    let directory = MeetingTitlesFixtures.temporaryDirectory("meeting-titles-default")
    let suite = "meeting-titles-default-\(UUID().uuidString)"
    let defaults: UserDefaults
    let fetcher: TitlesNetwork
    let freeSpace = FreeSpace()
    let changes = ChangeLog()
    let store: MeetingTitlesModelStore
    let meetings: URL
    let controller: MeetingTitlesController

    init(
        onByDefault: Bool = true,
        storedChoice: Bool? = nil,
        onlyCostlyNetwork: Bool = false,
        offline: Bool = false,
        stallsAutomaticRequests: Bool = false,
        installed: Bool = false,
        power: PowerSwitch? = nil
    ) {
        defaults = UserDefaults(suiteName: suite)!
        if let storedChoice { MeetingTitlesPreferences.setEnabled(storedChoice, userDefaults: defaults) }
        let body = Self.modelBytes
        let asset = MeetingTitlesModelAsset(
            identifier: "tiny-default", repository: "example/tiny", revision: "abc123", fileName: "tiny.gguf",
            expectedBytes: Int64(body.count),
            sha256: SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        )
        fetcher = TitlesNetwork(
            body: body, onlyCostlyNetwork: onlyCostlyNetwork, stallsAutomaticRequests: stallsAutomaticRequests
        )
        let freeSpace = self.freeSpace
        let network: any MeetingTitlesModelFetching = offline ? OfflineFetcher() : fetcher
        store = MeetingTitlesModelStore(
            asset: asset, rootDirectory: directory.appendingPathComponent("models", isDirectory: true),
            fetcher: network, availableDiskSpace: { _ in freeSpace.bytes }, retryDelays: []
        )
        if installed {
            try? FileManager.default.createDirectory(at: store.modelDirectory, withIntermediateDirectories: true)
            try? body.write(to: store.modelURL)
        }
        meetings = directory.appendingPathComponent("meetings", isDirectory: true)
        try? FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
        let meetingsFolder = meetings
        let changes = self.changes
        let clock = TitlesTestClock()
        let powerPoll: Duration = .seconds(7)
        controller = MeetingTitlesController(
            store: store, host: FakeTitlesHost(), defaults: defaults, meetingsDirectory: { meetingsFolder },
            onMeetingChanged: { url in
                changes.append("\(url.lastPathComponent) on \(power?.isOnBattery == true ? "battery" : "power")")
            },
            onByDefault: onByDefault,
            notificationCenter: NotificationCenter(),
            queueEnvironment: { controller in
                MeetingTitlesQueue.Environment(
                    isEnabled: { [weak controller] in controller?.canRunJobs ?? false },
                    isBusy: { false },
                    sleep: { interval in
                        if interval == powerPoll { power?.plugIn() }
                        await clock.sleep(interval)
                    },
                    now: { clock.now },
                    holdsCatchUp: { power?.isOnBattery ?? false },
                    powerPollInterval: powerPoll
                )
            }
        )
    }

    @discardableResult
    func meeting(_ name: String, title: String) -> URL {
        MeetingTitlesFixtures.writeMeeting(MeetingTitlesFixtures.meetingMarkdown(title: title), named: name, in: meetings)
    }

    func values(_ url: URL) -> [String: String] {
        TranscriptFrontmatter.values(in: (try? String(contentsOf: url, encoding: .utf8)) ?? "") ?? [:]
    }

    func tearDown() {
        controller.setEnabled(false)
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
}
