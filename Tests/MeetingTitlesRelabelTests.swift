import Foundation

/// Where a title's evidence comes from at save time, relabeling after
/// speaker names change, and the edges around the job: CRLF files, model
/// removal racing a download, and the helper's port.
@MainActor
func testMeetingTitlesRelabel() async {
    await runSuite("Each save route decides the title the right way") {
        let fixture = ControllerFixture()
        defer { fixture.tearDown() }
        let controller = fixture.controller
        controller.setEnabled(true)
        await controller.waitUntilIdle()

        let imported = fixture.meeting("import.md", title: "Voice memo 42", extra: ["imported_at: 2026-03-04T10:00:00Z"])
        let notImport = fixture.meeting("not-import.md", title: "Voice memo 43")
        let calendar = fixture.meeting("calendar.md", title: "Meeting with Priya and Marcus")
        let generated = fixture.meeting("generated.md", title: "Meeting at 9:00 AM")
        controller.noteSavedMeeting(at: imported, title: "Voice memo 42", origin: .importedFile)
        controller.noteSavedMeeting(at: notImport, title: "Voice memo 43", origin: .importedFile)
        // A recording that kept its calendar title, even one that reads like the rule's.
        controller.noteSavedMeeting(at: calendar, title: "Meeting with Priya and Marcus", origin: .recording)
        controller.noteSavedMeeting(at: generated, title: "Meeting at 9:00 AM", titleWasGenerated: true, origin: .recording)
        await controller.waitUntilIdle()

        assertEqual(fixture.values(imported)["ai_title"], "Vendor contract renewal", "an import's own name is the app's")
        assertNil(fixture.values(notImport)["ai_title"], "only a file that is an import counts as one")
        assertNil(fixture.values(calendar)["ai_title"], "a recording's own title is kept")
        assertNotNil(fixture.values(calendar)["ai_summary"])
        assertEqual(fixture.values(generated)["ai_title"], "Vendor contract renewal")
    }

    await runSuite("Speaker names changing after the label relabels once, keeping title ownership") {
        let fixture = ControllerFixture()
        defer { fixture.tearDown() }
        let controller = fixture.controller
        controller.setEnabled(true)
        let ruleTitled = fixture.meeting("rule.md", title: "Meeting at 10:05 AM", turns: unnamedTurns)
        let renamed = fixture.meeting("renamed.md", title: "Board prep", extra: ["title_set_by_user: true"], turns: unnamedTurns)
        let kept = fixture.meeting("kept.md", title: "Meeting at 10:05 AM", turns: unnamedTurns)
        controller.noteSavedMeeting(at: ruleTitled, title: "Meeting at 10:05 AM", titleWasGenerated: true, origin: .recording)
        controller.noteSavedMeeting(at: renamed, title: "Board prep", origin: .other)
        controller.noteSavedMeeting(at: kept, title: "Meeting at 10:05 AM", origin: .recording)
        await controller.waitUntilIdle()
        assertEqual(fixture.host.engine.chatBodies.count, 3)
        let firstSpeakers = fixture.values(ruleTitled)["ai_summary_speakers"]
        assertNotNil(firstSpeakers)
        assertEqual(fixture.values(ruleTitled)["ai_title"], "Vendor contract renewal")
        assertNil(fixture.values(kept)["ai_title"], "kept: the recording brought its title")

        // The review is answered: the speaker gets a name in every file.
        for url in [ruleTitled, renamed, kept] {
            let named = ((try? String(contentsOf: url, encoding: .utf8)) ?? "")
                .replacingOccurrences(of: "System/Speaker 1", with: "System/Dana")
            try? named.write(to: url, atomically: true, encoding: .utf8)
        }
        fixture.host.engine.reply = #"{"title": "Support contract decision", "line": "Dana confirmed the renewal.", "summary": "Dana compared the bids. The renewal goes ahead."}"#
        controller.libraryChanged(ids: [ruleTitled, renamed, kept].map { $0.standardizedFileURL.path })
        await controller.waitUntilIdle()

        assertEqual(fixture.host.engine.chatBodies.count, 6, "each meeting is labeled once more")
        assertTrue(fixture.host.engine.sentTranscripts.suffix(3).allSatisfy { $0.contains("Dana:") })
        assertFalse(fixture.values(ruleTitled)["ai_summary_speakers"] == firstSpeakers, "the new names are recorded")
        assertEqual(fixture.values(ruleTitled)["ai_title"], "Support contract decision", "the model's own earlier title may be replaced")
        assertEqual(fixture.values(ruleTitled)["ai_title_replaces"], "Meeting at 10:05 AM")
        assertEqual(fixture.values(ruleTitled)["ai_summary"], "Dana compared the bids. The renewal goes ahead.")
        assertNil(fixture.values(renamed)["ai_title"], "a rename still wins")
        assertNil(fixture.values(kept)["ai_title"], "a title kept before is kept again")
        assertEqual(fixture.values(kept)["ai_summary"], "Dana compared the bids. The renewal goes ahead.")

        // And it settles: nothing changed, nothing runs.
        controller.libraryChanged(ids: [ruleTitled, renamed, kept].map { $0.standardizedFileURL.path })
        await controller.waitUntilIdle()
        assertEqual(fixture.host.engine.chatBodies.count, 6, "no loop")
    }

    runSuite("The rescan reads past the frontmatter only for files changed since their label") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let label = MeetingTitlesLabel(title: "Vendor contract renewal", line: nil, summary: "Two bids were compared.")
        let speakers = MeetingTitlesSpeakers.fingerprint(of: MeetingTitlesTranscript.turns(
            fromMeetingMarkdown: MeetingTitlesFixtures.meetingMarkdown(turns: unnamedTurns)
        ))
        func labeled(_ name: String, stamp: Date) -> URL {
            let raw = MeetingTitlesFrontmatterWriter.markdown(
                byApplying: label, replaceableTitle: "Meeting with Priya", speakers: speakers,
                to: MeetingTitlesFixtures.meetingMarkdown(turns: unnamedTurns), generatedAt: stamp
            ) ?? ""
            let named = raw.replacingOccurrences(of: "System/Speaker 1", with: "System/Dana")
            return MeetingTitlesFixtures.writeMeeting(named, named: name, in: directory)
        }
        // Labeled long ago, names changed since (the file is newer): relabel.
        labeled("stale.md", stamp: Date(timeIntervalSince1970: 1_700_000_000))
        // Labeled "just now" by this write: the frontmatter alone says done.
        labeled("fresh.md", stamp: Date().addingTimeInterval(60))
        let names = MeetingTitlesController.backfillJobs(in: directory).map { $0.transcriptURL.lastPathComponent }
        assertEqual(names, ["stale.md"])
        assertTrue(MeetingTitlesController.changedSinceLabeled(values: [:], modifiedAt: Date()), "no stamp: check")

        // Other writes bump the modified time too (a star, a rename), so the
        // catch-up only looks at recent changes: an old one isn't read in
        // full on every launch.
        let window = MeetingTitlesController.relabelCheckWindow
        let later = MeetingTitlesController.backfillJobs(in: directory, now: Date().addingTimeInterval(window + 3_600))
        assertTrue(later.isEmpty, "a change older than the window is left alone")
        let labeledAt = Date(timeIntervalSince1970: 1_800_000_000)
        let stamped = [MeetingTitlesKeys.generatedAt: DateFormattingHelper.formatISO8601(labeledAt)]
        let changedAt = labeledAt.addingTimeInterval(600)
        assertFalse(MeetingTitlesController.changedSinceLabeled(values: stamped, modifiedAt: labeledAt.addingTimeInterval(2), now: changedAt))
        assertTrue(MeetingTitlesController.changedSinceLabeled(values: stamped, modifiedAt: changedAt, now: changedAt.addingTimeInterval(window)))
        assertFalse(MeetingTitlesController.changedSinceLabeled(values: stamped, modifiedAt: changedAt, now: changedAt.addingTimeInterval(window + 1)))
    }

    await runSuite("A CRLF file is not read as a meeting and is left byte for byte") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let crlf = MeetingTitlesFixtures.meetingMarkdown().replacingOccurrences(of: "\n", with: "\r\n")
        let url = MeetingTitlesFixtures.writeMeeting(crlf, named: "crlf.md", in: directory)
        let host = FakeTitlesHost()
        let queue = MeetingTitlesQueue(host: host, environment: .init(isEnabled: { true }, isBusy: { false }))
        var results: [MeetingTitlesJobResult] = []
        queue.onJobFinished = { _, result in results.append(result) }
        queue.enqueue(MeetingTitlesJob(transcriptURL: url, titleRule: .fromFile))
        await queue.waitUntilIdle()
        assertEqual(results, [.unreadable])
        assertEqual(host.startCount, 0)
        assertEqual(try? Data(contentsOf: url), Data(crlf.utf8))
        assertTrue(MeetingTitlesController.backfillJobs(in: directory).isEmpty)
    }

    runSuite("A repeated title: reads as the last one, as everywhere in the app") {
        let raw = MeetingTitlesFixtures.meetingMarkdown(title: "Meeting with Priya", extraFrontmatter: ["title: \"Board prep\""])
        let values = TranscriptFrontmatter.values(in: raw) ?? [:]
        assertEqual(values["title"], "Board prep")
        assertEqual(MeetingTitlesTitleOwnership.decide(values: values, rule: .appMade("Meeting with Priya")), .keep)
    }

    await runSuite("Free up space and turning the feature on don't race") {
        let fixture = ControllerFixture(installed: true)
        defer { fixture.tearDown() }
        let controller = fixture.controller
        let gate = RemovalGate()
        let modelDirectory = fixture.store.modelDirectory
        let log = fixture.log
        fixture.removal.set {
            gate.waitUntilReleased()
            try? FileManager.default.removeItem(at: modelDirectory)
            log.append("removed")
            return ModelCacheCleanupResult(removedBytes: 8, removedNames: ["meeting titles model"])
        }
        let removal = Task { @MainActor in try await controller.removeModelWhileOff() }
        while !controller.isRemovingModel { await Task.yield() }
        controller.setEnabled(true)
        assertEqual(fixture.log.entries, [], "the download waits for the removal")
        assertFalse({ if case .downloading = controller.modelStatus { return true }; return false }())
        gate.release()
        let result = try? await removal.value
        assertEqual(result?.removedNames, ["meeting titles model"])
        for _ in 0..<10_000 where fixture.log.entries.count < 2 { await Task.yield() }
        assertEqual(fixture.log.entries, ["removed", "fetch"], "the new download starts only after the removal")
    }

    await runSuite("Free up space keeps the model while Smarter cleanup uses it") {
        let fixture = ControllerFixture(installed: true)
        defer { fixture.tearDown() }
        let controller = fixture.controller
        let modelDirectory = fixture.store.modelDirectory
        fixture.removal.set {
            try? FileManager.default.removeItem(at: modelDirectory)
            return ModelCacheCleanupResult(removedBytes: 8, removedNames: ["meeting titles model"])
        }
        DictationCleanupPreferences.setEnabled(true, userDefaults: fixture.defaults)
        DictationCleanupPreferences.setSmartCleanupEnabled(true, userDefaults: fixture.defaults)
        assertFalse(controller.isEnabled, "Titles and summaries is off")
        assertTrue(controller.sharedModelIsInUse, "Smarter cleanup still needs the shared model")
        let kept = try? await controller.removeModelWhileOff()
        assertEqual(kept?.removedNames, [], "nothing is removed while Smarter cleanup is on")
        assertTrue(fixture.store.isInstalled)

        DictationCleanupPreferences.setEnabled(false, userDefaults: fixture.defaults)
        assertFalse(controller.sharedModelIsInUse, "Smarter cleanup only runs while Clean up pasted text is on")
        let removed = try? await controller.removeModelWhileOff()
        assertEqual(removed?.removedNames, ["meeting titles model"])
        assertFalse(fixture.store.isInstalled)
    }

    runSuite("The helper takes the first free port in its range") {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        listen(descriptor, 1)
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        let taken = Int(UInt16(bigEndian: bound.sin_port))
        assertFalse(MeetingTitlesLlamaServer.portIsFree(taken), "a port another process listens on is skipped")
        assertEqual(MeetingTitlesLlamaServer.defaultPorts.lowerBound, 17_893)
        assertFalse(MeetingTitlesLlamaServer.defaultPorts.contains(17_891), "never Writing's port")
        assertFalse(MeetingTitlesLlamaServer.defaultPorts.contains(17_875), "never Writing preview's port")
    }

    await runSuite("A transcript changed while the model read it is labeled again from the new file, keeping its title evidence") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = MeetingTitlesFixtures.writeMeeting(
            MeetingTitlesFixtures.meetingMarkdown(title: "Meeting with Priya and Marcus"), named: "call.md", in: directory
        )
        let engine = FakeTitlesEngine()
        let edits = TranscriptEdits(url: url)
        // A speaker rename lands while the first request runs, and nothing
        // tells the queue (Settings speaker edits post no library change).
        engine.onChatStarted = { edits.renameOnce(from: "System/Marcus", to: "System/Dana") }
        let clock = TitlesTestClock()
        let host = FakeTitlesHost(engine: engine, clock: clock)
        var queue: MeetingTitlesQueue?
        queue = MeetingTitlesQueue(host: host, environment: .init(
            isEnabled: { true },
            isBusy: { false },
            sleep: { await clock.queueOnlySleep($0) },
            now: { clock.now },
            runningPollInterval: TitlesTestClock.parkedWatcherPoll
        ))
        var results: [MeetingTitlesJobResult] = []
        queue?.onJobFinished = { job, result in
            results.append(result)
            // A change notice that does arrive says only "read the file"; it
            // must not wipe the evidence the save brought.
            if result == .transcriptChanged {
                queue?.enqueueBackfill([MeetingTitlesJob(transcriptURL: job.transcriptURL, titleRule: .fromFile)])
            }
        }
        queue?.enqueue(MeetingTitlesJob(transcriptURL: url, titleRule: .appMade("Meeting with Priya and Marcus")))
        await queue?.waitUntilIdle()

        assertEqual(results, [.transcriptChanged, .written], "the stale label is dropped, then the new file is labeled")
        assertEqual(engine.chatBodies.count, 2, "one relabel, not one per notice")
        assertTrue(engine.sentTranscripts.last?.contains("Dana:") ?? false, "the relabel reads the renamed file")
        let raw = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let values = TranscriptFrontmatter.values(in: raw) ?? [:]
        assertEqual(values["ai_summary_speakers"],
                    MeetingTitlesSpeakers.fingerprint(of: MeetingTitlesTranscript.turns(fromMeetingMarkdown: raw)),
                    "labeled from the speakers on disk now")
        // From the file alone the old rule title no longer matches its
        // speakers, so only the save's evidence lets the label stand in.
        assertEqual(values["ai_title"], "Vendor contract renewal", "the save's title evidence is kept")
        assertEqual(host.events.last, "stop", "the helper stops once the queue is empty")
    }

    await runSuite("A transcript that keeps changing is relabeled only a bounded number of times") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = MeetingTitlesFixtures.writeMeeting(MeetingTitlesFixtures.meetingMarkdown(), named: "busy.md", in: directory)
        let engine = FakeTitlesEngine()
        let edits = TranscriptEdits(url: url)
        engine.onChatStarted = { edits.editEveryTime() }
        let clock = TitlesTestClock()
        let host = FakeTitlesHost(engine: engine, clock: clock)
        let queue = MeetingTitlesQueue(host: host, environment: .init(
            isEnabled: { true },
            isBusy: { false },
            sleep: { await clock.queueOnlySleep($0) },
            now: { clock.now },
            runningPollInterval: TitlesTestClock.parkedWatcherPoll,
            transcriptChangedRetries: 2
        ))
        var results: [MeetingTitlesJobResult] = []
        queue.onJobFinished = { _, result in results.append(result) }
        queue.enqueue(MeetingTitlesJob(transcriptURL: url, titleRule: .appMade("Meeting with Priya")))
        await queue.waitUntilIdle()

        assertEqual(results, [.transcriptChanged, .transcriptChanged, .transcriptChanged],
                    "the first try and two relabels, then the queue lets it go")
        assertFalse(queue.isDraining, "the queue drained instead of looping")
        assertTrue(queue.pending.isEmpty)
        let values = TranscriptFrontmatter.values(in: (try? String(contentsOf: url, encoding: .utf8)) ?? "") ?? [:]
        assertNil(values["ai_summary_version"], "nothing stale was written, so a later rescan still picks it up")
    }

    await runSuite("A save while the job runs starts its relabel count over, and the run it replaced costs nothing") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = MeetingTitlesFixtures.writeMeeting(MeetingTitlesFixtures.meetingMarkdown(), named: "saved.md", in: directory)
        let engine = FakeTitlesEngine()
        let edits = TranscriptEdits(url: url)
        engine.onChatStarted = { edits.editEveryTime() }
        let clock = TitlesTestClock()
        var queue: MeetingTitlesQueue?
        var looks = 0
        queue = MeetingTitlesQueue(host: FakeTitlesHost(engine: engine, clock: clock), environment: .init(
            isEnabled: { true },
            isBusy: { false },
            // Asked once per run, while that run's job is the running one.
            isAwaitingSpeakerReview: { url, _ in
                looks += 1
                // The second run: the meeting is saved again meanwhile.
                if looks == 2 { queue?.enqueue(MeetingTitlesJob(transcriptURL: url, titleRule: .appMade("Meeting with Priya"))) }
                return false
            },
            sleep: { await clock.queueOnlySleep($0) },
            now: { clock.now },
            runningPollInterval: TitlesTestClock.parkedWatcherPoll,
            transcriptChangedRetries: 2
        ))
        var results: [MeetingTitlesJobResult] = []
        queue?.onJobFinished = { _, result in results.append(result) }
        queue?.enqueue(MeetingTitlesJob(transcriptURL: url, titleRule: .appMade("Meeting with Priya")))
        await queue?.waitUntilIdle()
        // Two runs for the first save (one relabel spent, the second run
        // replaced by the new save), then the new save's own three.
        assertEqual(results, Array(repeating: MeetingTitlesJobResult.transcriptChanged, count: 5),
                    "the new save gets the full count")
    }

    await runSuite("A labeled meeting clears its relabel count, even with a copy already queued") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = MeetingTitlesFixtures.writeMeeting(MeetingTitlesFixtures.meetingMarkdown(), named: "copy.md", in: directory)
        let engine = FakeTitlesEngine()
        let edits = TranscriptEdits(url: url)
        // Every request but the third sees the file change under it.
        engine.onChatStarted = { edits.editEveryTime(except: 3) }
        let clock = TitlesTestClock()
        var queue: MeetingTitlesQueue?
        queue = MeetingTitlesQueue(host: FakeTitlesHost(engine: engine, clock: clock), environment: .init(
            isEnabled: { true },
            isBusy: { false },
            sleep: { await clock.queueOnlySleep($0) },
            now: { clock.now },
            runningPollInterval: TitlesTestClock.parkedWatcherPoll,
            transcriptChangedRetries: 2
        ))
        var results: [MeetingTitlesJobResult] = []
        queue?.onJobFinished = { job, result in
            results.append(result)
            guard result == .written, results.filter({ $0 == .written }).count == 1 else { return }
            // Right after the label lands a speaker is renamed and a recheck queued.
            edits.renameOnce(from: "System/Priya", to: "System/Lena")
            queue?.enqueueBackfill([MeetingTitlesJob(transcriptURL: job.transcriptURL, titleRule: .fromFile)])
        }
        queue?.enqueue(MeetingTitlesJob(transcriptURL: url, titleRule: .appMade("Meeting with Priya")))
        await queue?.waitUntilIdle()
        assertEqual(results, [.transcriptChanged, .transcriptChanged, .written, .transcriptChanged, .transcriptChanged, .transcriptChanged],
                    "the recheck gets its own first try and two relabels")
    }

    await runSuite("A relabeled saved meeting keeps its place ahead of older ones and never waits for power") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let older = MeetingTitlesFixtures.writeMeeting(MeetingTitlesFixtures.meetingMarkdown(), named: "older.md", in: directory)
        let newest = MeetingTitlesFixtures.writeMeeting(
            MeetingTitlesFixtures.meetingMarkdown(title: "Meeting with Priya and Marcus"), named: "newest.md", in: directory
        )
        let engine = FakeTitlesEngine()
        let edits = TranscriptEdits(url: newest)
        // The first request (the newest meeting's) sees a speaker renamed.
        engine.onChatStarted = { edits.renameOnce(from: "System/Marcus", to: "System/Dana") }
        let clock = TitlesTestClock()
        var queue: MeetingTitlesQueue?
        var rescanQueued = false
        queue = MeetingTitlesQueue(host: FakeTitlesHost(engine: engine, clock: clock), environment: .init(
            isEnabled: { true },
            isBusy: { false },
            isAwaitingSpeakerReview: { url, _ in
                // While the newest meeting runs, the rescan queues it too (at
                // the back, as a job that waits for power).
                if url.lastPathComponent == "newest.md", !rescanQueued {
                    rescanQueued = true
                    queue?.enqueueBackfill([MeetingTitlesJob(transcriptURL: url, titleRule: .fromFile)], waitsForPower: true)
                }
                return false
            },
            sleep: { await clock.queueOnlySleep($0) },
            now: { clock.now },
            runningPollInterval: TitlesTestClock.parkedWatcherPoll,
            // On battery for ten virtual minutes.
            holdsCatchUp: { clock.now < 1_000 + 600 }
        ))
        var finished: [String] = []
        var activities: [MeetingTitlesQueue.Activity] = []
        queue?.onActivityChange = { activities.append($0) }
        queue?.onJobFinished = { job, result in finished.append("\(job.transcriptURL.lastPathComponent) \(result)") }
        queue?.enqueue(MeetingTitlesJob(transcriptURL: older, titleRule: .appMade("Meeting with Priya")))
        queue?.enqueue(MeetingTitlesJob(transcriptURL: newest, titleRule: .appMade("Meeting with Priya and Marcus")))
        await queue?.waitUntilIdle()
        assertEqual(finished, ["newest.md transcriptChanged", "newest.md written", "older.md written"],
                    "the newest save is relabeled before the older one")
        assertFalse(activities.contains(.waitingForPower), "a saved meeting never waits for power")
        assertTrue(clock.now < 1_000 + 600, "nothing waited out the battery hold")
    }
}

/// Edits a meeting's transcript from inside the fake engine's chat.
private final class TranscriptEdits: @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    private var renamed = false
    private var count = 0

    init(url: URL) { self.url = url }

    func renameOnce(from old: String, to new: String) {
        guard lock.withLock({ defer { renamed = true }; return !renamed }) else { return }
        rewrite { $0.replacingOccurrences(of: old, with: new) }
    }

    /// A different text fix on every call (but call `except`), keeping every name.
    func editEveryTime(except skipped: Int? = nil) {
        let n = lock.withLock { count += 1; return count }
        guard n != skipped else { return }
        rewrite { $0.replacingOccurrences(of: "slow last quarter", with: "slow last quarter (\(n))") }
    }

    private func rewrite(_ change: (String) -> String) {
        let raw = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        try? change(raw).write(to: url, atomically: true, encoding: .utf8)
    }
}

private let unnamedTurns: [(String, String, String)] = [
    ("00:01", "Mic/You", "Thanks for joining. I wanted to go over the two vendor bids before the contract runs out next month."),
    ("00:09", "System/Speaker 1", "Sure. The current vendor came back about ten percent cheaper over a full year than the new one."),
    ("00:21", "Mic/You", "Support response times were slow last quarter though, so that is the one risk I would flag."),
    ("00:33", "System/Speaker 1", "Okay, so we renew with the current vendor for one year and watch support closely."),
]

/// A controller over temp folders with a fake engine and a fetcher that
/// only logs. Nothing touches real app state.
@MainActor
private final class ControllerFixture {
    let directory = MeetingTitlesFixtures.temporaryDirectory()
    let suite = "meeting-titles-tests-\(UUID().uuidString)"
    let defaults: UserDefaults
    let store: MeetingTitlesModelStore
    let host = FakeTitlesHost()
    let log = EventLog()
    let meetings: URL
    let controller: MeetingTitlesController
    /// What Free up space does in the test, set before `removeModelWhileOff`.
    let removal: RemovalBox

    init(installed: Bool = true) {
        defaults = UserDefaults(suiteName: suite)!
        let models = directory.appendingPathComponent("models", isDirectory: true)
        store = MeetingTitlesModelStore(
            asset: tinyAsset, rootDirectory: models, fetcher: LoggingFetcher(log: log), retryDelays: []
        )
        if installed {
            try? FileManager.default.createDirectory(at: store.modelDirectory, withIntermediateDirectories: true)
            try? Data("GGUF1234".utf8).write(to: store.modelURL)
        }
        meetings = directory.appendingPathComponent("meetings", isDirectory: true)
        try? FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
        let meetingsFolder = meetings
        let removal = RemovalBox()
        self.removal = removal
        controller = MeetingTitlesController(
            store: store, host: host, defaults: defaults, meetingsDirectory: { meetingsFolder },
            notificationCenter: NotificationCenter(),
            removeModelFiles: { try removal.run() }
        )
    }

    func meeting(
        _ name: String,
        title: String,
        extra: [String] = [],
        turns: [(String, String, String)] = MeetingTitlesFixtures.defaultTurns
    ) -> URL {
        MeetingTitlesFixtures.writeMeeting(
            MeetingTitlesFixtures.meetingMarkdown(title: title, extraFrontmatter: extra, turns: turns), named: name, in: meetings
        )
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

private final class RemovalBox: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () throws -> ModelCacheCleanupResult)?

    func set(_ action: @escaping @Sendable () throws -> ModelCacheCleanupResult) { lock.withLock { self.action = action } }

    func run() throws -> ModelCacheCleanupResult {
        guard let action = lock.withLock({ action }) else { return .empty }
        return try action()
    }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    var entries: [String] { lock.withLock { items } }
    func append(_ entry: String) { lock.withLock { items.append(entry) } }
}

private final class RemovalGate: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    func waitUntilReleased() { semaphore.wait() }
    func release() { semaphore.signal() }
}

private let tinyAsset = MeetingTitlesModelAsset(
    identifier: "tiny", repository: "example/tiny", revision: "abc", fileName: "tiny.gguf",
    expectedBytes: 8, sha256: String(repeating: "0", count: 64)
)

/// Logs each fetch and fails it, so a started download is visible.
private struct LoggingFetcher: MeetingTitlesModelFetching {
    let log: EventLog

    func fetch(
        _ request: URLRequest,
        onResponse: @escaping @Sendable (Int, [String: String]) throws -> Void,
        onData: @escaping @Sendable (Data) throws -> Void
    ) async throws {
        log.append("fetch")
        throw MeetingTitlesModelFailure.offline
    }
}
