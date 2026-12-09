import Foundation

@MainActor
func testMeetingTitlesQueue() async {
    await runSuite("A saved meeting gets its title, line and summary from the engine") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = MeetingTitlesFixtures.writeMeeting(MeetingTitlesFixtures.meetingMarkdown(), named: "a.md", in: directory)
        let host = FakeTitlesHost()
        let queue = MeetingTitlesQueue(host: host, environment: .init(isEnabled: { true }, isBusy: { false }))
        var results: [MeetingTitlesJobResult] = []
        queue.onJobFinished = { _, result in results.append(result) }
        queue.enqueue(MeetingTitlesJob(transcriptURL: url, titleRule: .appMade("Meeting with Priya")))
        await queue.waitUntilIdle()

        assertEqual(results, [.written])
        let values = TranscriptFrontmatter.values(in: (try? String(contentsOf: url, encoding: .utf8)) ?? "") ?? [:]
        assertEqual(values["ai_title"], "Vendor contract renewal")
        assertEqual(host.events, ["start", "stop"], "the engine starts for the job and stops when the queue empties")
        let sent = host.engine.sentTranscripts.first ?? ""
        assertTrue(sent.contains("You: Thanks for joining."), "the recorder is You")
        assertTrue(sent.contains("Priya: Sure."), "named speakers keep their names")
    }

    await runSuite("With the feature off nothing runs") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = MeetingTitlesFixtures.writeMeeting(MeetingTitlesFixtures.meetingMarkdown(), named: "a.md", in: directory)
        let host = FakeTitlesHost()
        let queue = MeetingTitlesQueue(host: host, environment: .init(isEnabled: { false }, isBusy: { false }))
        queue.enqueue(MeetingTitlesJob(transcriptURL: url, titleRule: .appMade("Meeting with Priya")))
        queue.enqueueBackfill([MeetingTitlesJob(transcriptURL: url, titleRule: .fromFile)])
        await queue.waitUntilIdle()
        assertEqual(host.events, [])
        assertNil(TranscriptFrontmatter.values(in: (try? String(contentsOf: url, encoding: .utf8)) ?? "")?["ai_summary_version"])
    }

    await runSuite("Done and too-short meetings are skipped without starting the engine") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let done = MeetingTitlesFixtures.writeMeeting(
            MeetingTitlesFixtures.labeledMeetingMarkdown(), named: "done.md", in: directory
        )
        let short = MeetingTitlesFixtures.writeMeeting(
            MeetingTitlesFixtures.meetingMarkdown(turns: [("00:01", "Mic/You", "Testing one two.")]), named: "short.md", in: directory
        )
        let shortBefore = try? String(contentsOf: short, encoding: .utf8)
        let host = FakeTitlesHost()
        let queue = MeetingTitlesQueue(host: host, environment: .init(isEnabled: { true }, isBusy: { false }))
        var results: [MeetingTitlesJobResult] = []
        queue.onJobFinished = { _, result in results.append(result) }
        queue.enqueueBackfill([
            MeetingTitlesJob(transcriptURL: done, titleRule: .fromFile),
            MeetingTitlesJob(transcriptURL: short, titleRule: .fromFile),
        ])
        await queue.waitUntilIdle()
        assertEqual(results, [.alreadyCurrent, .tooShort])
        assertEqual(host.startCount, 0)
        let shortAfter = (try? String(contentsOf: short, encoding: .utf8)) ?? ""
        assertEqual(TranscriptFrontmatter.body(in: shortAfter), TranscriptFrontmatter.body(in: shortBefore ?? ""), "a too-short meeting's body is untouched")
        let shortValues = TranscriptFrontmatter.values(in: shortAfter) ?? [:]
        assertEqual(shortValues["ai_summary_status"], "too_short", "the outcome is recorded")
        assertEqual(shortValues["ai_summary_version"], "1", "so it is skipped until the version changes")
        assertNil(shortValues["ai_summary"])
        assertFalse(MeetingTitlesController.backfillJobs(in: directory).contains { $0.transcriptURL.lastPathComponent == "short.md" })
    }

    await runSuite("No job starts during a recording or dictation; it waits, then waits out the quiet period") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = MeetingTitlesFixtures.writeMeeting(MeetingTitlesFixtures.meetingMarkdown(), named: "a.md", in: directory)
        let clock = TitlesTestClock()
        let host = FakeTitlesHost(clock: clock)
        let busyUntil = clock.now + 15
        let queue = MeetingTitlesQueue(host: host, environment: .init(
            isEnabled: { true },
            isBusy: { clock.now < busyUntil },
            sleep: { await clock.queueOnlySleep($0) },
            now: { clock.now },
            runningPollInterval: TitlesTestClock.parkedWatcherPoll
        ))
        queue.enqueue(MeetingTitlesJob(transcriptURL: url, titleRule: .appMade("Meeting with Priya")))
        await queue.waitUntilIdle()
        assertEqual(host.events, ["stop", "start", "stop"], "the helper only starts once, after the wait")
        assertTrue((host.startTimes.first ?? 0) >= busyUntil + 45, "45 quiet seconds after the last busy moment")
        assertEqual(TranscriptFrontmatter.values(in: (try? String(contentsOf: url, encoding: .utf8)) ?? "")?["ai_summary_version"], "1")
    }

    await runSuite("Backfill runs newest first, behind a just-saved meeting") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = MeetingTitlesFixtures.writeMeeting(MeetingTitlesFixtures.meetingMarkdown(date: "2026-01-02"), named: "old.md", in: directory)
        let middle = MeetingTitlesFixtures.writeMeeting(MeetingTitlesFixtures.meetingMarkdown(date: "2026-02-02"), named: "middle.md", in: directory)
        let newest = MeetingTitlesFixtures.writeMeeting(MeetingTitlesFixtures.meetingMarkdown(date: "2026-03-02"), named: "newest.md", in: directory)
        MeetingTitlesFixtures.writeMeeting(
            MeetingTitlesFixtures.labeledMeetingMarkdown(date: "2026-03-03"),
            named: "done.md", in: directory
        )
        MeetingTitlesFixtures.writeMeeting("---\ncapture_type: dictation_day\n---\nhi\n", named: "dictation.md", in: directory)

        let jobs = MeetingTitlesController.backfillJobs(in: directory)
        assertEqual(jobs.map { $0.transcriptURL.lastPathComponent }, ["newest.md", "middle.md", "old.md"])

        let saved = MeetingTitlesFixtures.writeMeeting(MeetingTitlesFixtures.meetingMarkdown(date: "2026-03-05"), named: "saved.md", in: directory)
        let host = FakeTitlesHost()
        let queue = MeetingTitlesQueue(host: host, environment: .init(isEnabled: { true }, isBusy: { false }))
        var order: [String] = []
        queue.onJobFinished = { job, _ in order.append(job.transcriptURL.lastPathComponent) }
        queue.enqueueBackfill(jobs)
        queue.enqueue(MeetingTitlesJob(transcriptURL: saved, titleRule: .appMade("Meeting with Priya")))
        await queue.waitUntilIdle()
        assertEqual(order, ["saved.md", "newest.md", "middle.md", "old.md"])
        _ = (old, middle, newest)
    }

    await runSuite("Backfill only stands in for the app's own rule title") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ruleTitled = MeetingTitlesFixtures.writeMeeting(
            MeetingTitlesFixtures.meetingMarkdown(title: "Meeting with Priya and Marcus"), named: "rule.md", in: directory
        )
        let named = MeetingTitlesFixtures.writeMeeting(MeetingTitlesFixtures.meetingMarkdown(title: "Board prep"), named: "named.md", in: directory)
        let host = FakeTitlesHost()
        let queue = MeetingTitlesQueue(host: host, environment: .init(isEnabled: { true }, isBusy: { false }))
        queue.enqueueBackfill([
            MeetingTitlesJob(transcriptURL: ruleTitled, titleRule: .fromFile),
            MeetingTitlesJob(transcriptURL: named, titleRule: .fromFile),
        ])
        await queue.waitUntilIdle()
        let ruleValues = TranscriptFrontmatter.values(in: (try? String(contentsOf: ruleTitled, encoding: .utf8)) ?? "") ?? [:]
        let namedValues = TranscriptFrontmatter.values(in: (try? String(contentsOf: named, encoding: .utf8)) ?? "") ?? [:]
        assertEqual(ruleValues["ai_title"], "Vendor contract renewal")
        assertNil(namedValues["ai_title"], "a title that isn't the rule title may be the person's")
        assertNil(namedValues["title_set_by_user"], "the rescan never infers the rename mark")
        assertNil(ruleValues["title_set_by_user"])
        assertNotNil(namedValues["ai_summary"])
    }

    await runSuite("An unusable reply writes nothing; a missing engine keeps the job for later") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = MeetingTitlesFixtures.writeMeeting(MeetingTitlesFixtures.meetingMarkdown(), named: "a.md", in: directory)
        let before = try? String(contentsOf: url, encoding: .utf8)
        let host = FakeTitlesHost(engine: FakeTitlesEngine(reply: "not json"))
        let queue = MeetingTitlesQueue(host: host, environment: .init(isEnabled: { true }, isBusy: { false }))
        var results: [MeetingTitlesJobResult] = []
        queue.onJobFinished = { _, result in results.append(result) }
        queue.enqueue(MeetingTitlesJob(transcriptURL: url, titleRule: .appMade("Meeting with Priya")))
        await queue.waitUntilIdle()
        assertEqual(results, [.unusableReply])
        let after = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        assertEqual(TranscriptFrontmatter.body(in: after), TranscriptFrontmatter.body(in: before ?? ""))
        let afterValues = TranscriptFrontmatter.values(in: after) ?? [:]
        assertEqual(afterValues["ai_summary_status"], "no_usable_reply", "recorded, so it isn't sent to the model on every launch")
        assertNil(afterValues["ai_title"])
        assertNil(afterValues["ai_summary"])

        let fresh = MeetingTitlesFixtures.writeMeeting(MeetingTitlesFixtures.meetingMarkdown(), named: "b.md", in: directory)
        let broken = FakeTitlesHost()
        broken.startFails = true
        let retryQueue = MeetingTitlesQueue(host: broken, environment: .init(isEnabled: { true }, isBusy: { false }))
        retryQueue.enqueue(MeetingTitlesJob(transcriptURL: fresh, titleRule: .appMade("Meeting with Priya")))
        await retryQueue.waitUntilIdle()
        assertEqual(retryQueue.activity, .engineUnavailable)
        assertEqual(retryQueue.pending.count, 1, "the job waits for the next try")
        assertNil(TranscriptFrontmatter.values(in: (try? String(contentsOf: fresh, encoding: .utf8)) ?? "")?["ai_summary_version"], "a transient failure records nothing")
    }

    await runSuite("A title-only reply for a meeting whose title stays is recorded, so it isn't sent again") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = MeetingTitlesFixtures.writeMeeting(
            MeetingTitlesFixtures.meetingMarkdown(title: "Board prep"), named: "kept.md", in: directory
        )
        let before = try? String(contentsOf: url, encoding: .utf8)
        let titleOnly = #"{"title": "Vendor contract renewal", "line": "", "summary": ""}"#
        let result = await MeetingTitlesJobRunner.run(
            MeetingTitlesJob(transcriptURL: url, titleRule: .unknown),
            host: FakeTitlesHost(engine: FakeTitlesEngine(reply: titleOnly))
        )
        assertEqual(result, .unusableReply)
        let after = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let values = TranscriptFrontmatter.values(in: after) ?? [:]
        assertEqual(values["title"], "Board prep", "the kept title stays")
        assertNil(values["ai_title"], "the model's title doesn't stand in for a kept one")
        assertEqual(values["ai_summary_status"], "no_usable_reply", "recorded like an unusable reply")
        assertEqual(TranscriptFrontmatter.body(in: after), TranscriptFrontmatter.body(in: before ?? ""), "the body is untouched")

        let again = await MeetingTitlesJobRunner.run(
            MeetingTitlesJob(transcriptURL: url, titleRule: .unknown),
            host: FakeTitlesHost(engine: FakeTitlesEngine(reply: titleOnly))
        )
        assertEqual(again, .alreadyCurrent, "the next pass doesn't call the model again")
    }

    runSuite("Only positive evidence makes a title replaceable; everything else is kept and never marked") {
        typealias Ownership = MeetingTitlesTitleOwnership
        // Time titles and "Quick notes" count by shape, so time-zone,
        // 12/24-hour and later speaker naming don't matter.
        for title in ["Meeting at 3:05 PM", "Meeting at 15:05", "Meeting at 6:05\u{202F}PM", "Meeting at 3.05 p.m.", "Quick notes"] {
            assertEqual(
                Ownership.decide(values: ["title": title], rule: .fromFile) { "Meeting with Priya" },
                .replaceable(MeetingTitlesKeys.normalizedTitle(title)), title
            )
        }
        // "Meeting with <names>" only when the file's own speakers give exactly that.
        assertEqual(Ownership.decide(values: ["title": "Meeting with Priya"], rule: .fromFile) { "Meeting with Priya" }, .replaceable("Meeting with Priya"))
        assertEqual(Ownership.decide(values: ["title": "Meeting with Legal"], rule: .fromFile) { "Meeting with Priya" }, .keep, "typed, not the rule's")
        assertEqual(Ownership.decide(values: ["title": "Meeting with Speaker 1"], rule: .fromFile) { "Meeting at 3:05 PM" }, .keep)
        assertEqual(Ownership.decide(values: ["title": "Meeting with Priya"], rule: .fromFile) { nil }, .keep)
        // A pre-feature rename, a calendar title, a renamed import: kept, no mark.
        assertEqual(Ownership.decide(values: ["title": "Board prep"], rule: .fromFile), .keep)
        assertEqual(Ownership.decide(values: ["title": "Q3 planning"], rule: .fromFile), .keep, "calendar")
        assertEqual(
            Ownership.decide(values: ["title": "Board prep", "imported_at": "2026-03-04T10:00:00Z"], rule: .fromFile),
            .keep, "an import renamed on an older build"
        )
        // Positive evidence.
        assertEqual(Ownership.decide(values: ["title": "Weekly thing"], rule: .appMade("Weekly thing")), .replaceable("Weekly thing"))
        assertEqual(
            Ownership.decide(values: ["title": "Voice memo 42", "imported_at": "2026-03-04T10:00:00Z"], rule: .importNamed("Voice memo 42")),
            .replaceable("Voice memo 42")
        )
        assertEqual(Ownership.decide(values: ["title": "Voice memo 42"], rule: .importNamed("Voice memo 42")), .keep, "not an import file")
        assertEqual(
            Ownership.decide(values: ["title": "Pricing", "ai_title_replaces": "Pricing"], rule: .fromFile), .replaceable("Pricing")
        )
        // A recording's own (calendar) title is kept even when it looks like the rule's.
        assertEqual(Ownership.decide(values: ["title": "Meeting with Priya"], rule: .unknown) { "Meeting with Priya" }, .keep)
        // An earlier label that kept the title keeps it on a relabel.
        assertEqual(
            Ownership.decide(values: ["title": "Meeting with Priya", "ai_summary_version": "1"], rule: .fromFile) { "Meeting with Priya" },
            .keep
        )
        // The title changed between enqueue and run.
        assertEqual(Ownership.decide(values: ["title": "Board prep"], rule: .appMade("Meeting at 9:00 AM")), .keep)
        // The mark always wins and is never inferred.
        assertEqual(Ownership.decide(values: ["title": "Meeting at 9:00 AM", "title_set_by_user": "true"], rule: .appMade("Meeting at 9:00 AM")), .keep)
        assertEqual(Ownership.decide(values: [:], rule: .fromFile), .noTitle)
    }

    runSuite("Before Transcribe again, the old file's evidence is remembered: app-made or unknown") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let rule = MeetingTitlesFixtures.writeMeeting(
            MeetingTitlesFixtures.meetingMarkdown(title: "Meeting with Priya and Marcus"), named: "rule.md", in: directory
        )
        let marked = MeetingTitlesFixtures.writeMeeting(
            MeetingTitlesFixtures.meetingMarkdown(title: "Meeting with Priya", extraFrontmatter: ["title_set_by_user: true"]),
            named: "marked.md", in: directory
        )
        let other = MeetingTitlesFixtures.writeMeeting(MeetingTitlesFixtures.meetingMarkdown(title: "Board prep"), named: "other.md", in: directory)
        let aiBase = MeetingTitlesFixtures.writeMeeting(
            MeetingTitlesFixtures.meetingMarkdown(title: "Pricing", extraFrontmatter: ["ai_title_replaces: \"Pricing\""]),
            named: "ai.md", in: directory
        )
        assertEqual(MeetingTitlesController.retranscriptionRule(at: rule), .appMade("Meeting with Priya and Marcus"))
        assertEqual(MeetingTitlesController.retranscriptionRule(at: marked), .unknown, "the replacement carries the mark itself")
        assertEqual(MeetingTitlesController.retranscriptionRule(at: other), .unknown)
        assertEqual(MeetingTitlesController.retranscriptionRule(at: aiBase), .appMade("Pricing"))
    }

    await runSuite("A carried rename mark keeps the name, even one that looks like a rule title") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // What "Transcribe again" leaves: a fresh file with the mark carried over.
        let url = MeetingTitlesFixtures.writeMeeting(
            MeetingTitlesFixtures.meetingMarkdown(title: "Meeting with Priya", extraFrontmatter: ["title_set_by_user: true"]),
            named: "renamed.md", in: directory
        )
        let host = FakeTitlesHost()
        let queue = MeetingTitlesQueue(host: host, environment: .init(isEnabled: { true }, isBusy: { false }))
        queue.enqueue(MeetingTitlesJob(transcriptURL: url, titleRule: .fromFile))
        await queue.waitUntilIdle()
        let values = TranscriptFrontmatter.values(in: (try? String(contentsOf: url, encoding: .utf8)) ?? "") ?? [:]
        assertNil(values["ai_title"], "ai_title never stands in for the name")
        assertEqual(values["title"], "Meeting with Priya")
        assertEqual(values["title_set_by_user"], "true")
        assertNotNil(values["ai_summary"], "the meeting still gets its summary")
    }

    await runSuite("The rescan replaces drifted rule titles, keeps everything else, and never writes the mark") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let titles = [
            ("tz.md", "Meeting at 6:05 PM", [String]()),             // saved in another time zone
            ("24h.md", "Meeting at 18:05", []),                       // saved with a 24-hour clock
            ("rule.md", "Meeting with Priya and Marcus", []),         // the rule's own names
            ("quick.md", "Quick notes", []),
            ("typed.md", "Meeting with Legal", []),                   // looks like a rule title, isn't
            ("old-rename.md", "Board prep", []),                      // renamed before Rename wrote marks
            ("calendar.md", "Q3 planning", []),                       // a calendar title
            ("renamed-import.md", "Partner brief", ["imported_at: 2026-03-04T10:00:00Z"]),
        ]
        for (name, title, extra) in titles {
            MeetingTitlesFixtures.writeMeeting(MeetingTitlesFixtures.meetingMarkdown(title: title, extraFrontmatter: extra), named: name, in: directory)
        }
        let host = FakeTitlesHost()
        let queue = MeetingTitlesQueue(host: host, environment: .init(isEnabled: { true }, isBusy: { false }))
        queue.enqueueBackfill(MeetingTitlesController.backfillJobs(in: directory))
        await queue.waitUntilIdle()
        func values(_ name: String) -> [String: String] {
            TranscriptFrontmatter.values(in: (try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)) ?? "") ?? [:]
        }
        for name in ["tz.md", "24h.md", "rule.md", "quick.md"] {
            assertEqual(values(name)["ai_title"], "Vendor contract renewal", "\(name): the app's title is replaceable")
        }
        for name in ["old-rename.md", "calendar.md", "renamed-import.md", "typed.md"] {
            assertNil(values(name)["ai_title"], "\(name): kept")
            assertNotNil(values(name)["ai_summary"], "\(name): still gets the summary")
        }
        for (name, _, _) in titles {
            assertNil(values(name)["title_set_by_user"], "\(name): the rescan never writes the mark")
        }
    }

    await runSuite("A job already running stops when the app gets busy, then runs again once it's free") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = MeetingTitlesFixtures.writeMeeting(
            MeetingTitlesFixtures.meetingMarkdown(title: "Meeting with Priya and Marcus"), named: "a.md", in: directory
        )
        let controls = RunningJobControls()
        let engine = FakeTitlesEngine()
        engine.blockChat = true
        engine.onChatStarted = { controls.chatStarted(engine: engine) }
        let clock = TitlesTestClock()
        let host = FakeTitlesHost(engine: engine)
        let queue = MeetingTitlesQueue(host: host, environment: .init(
            isEnabled: { true },
            isBusy: { controls.isBusy },
            sleep: { interval in
                if interval == .seconds(5) { controls.busyPoll(engine: engine) }
                await clock.sleep(interval)
            },
            now: { clock.now }
        ))
        var results: [MeetingTitlesJobResult] = []
        queue.onJobFinished = { _, result in results.append(result) }
        queue.enqueue(MeetingTitlesJob(transcriptURL: url, titleRule: .fromFile))
        await queue.waitUntilIdle()
        assertEqual(results, [.cancelled, .written])
        assertEqual(host.events, ["start", "stop", "stop", "start", "stop"], "the helper stops while busy and starts again after")
        assertEqual(TranscriptFrontmatter.values(in: (try? String(contentsOf: url, encoding: .utf8)) ?? "")?["ai_summary_version"], "1")
    }

    await runSuite("Turning the feature off mid-job cancels it and writes nothing") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = MeetingTitlesFixtures.writeMeeting(
            MeetingTitlesFixtures.meetingMarkdown(title: "Meeting with Priya and Marcus"), named: "a.md", in: directory
        )
        let before = try? String(contentsOf: url, encoding: .utf8)
        let controls = RunningJobControls()
        let engine = FakeTitlesEngine()
        engine.blockChat = true
        engine.onChatStarted = { controls.turnOff() }
        let host = FakeTitlesHost(engine: engine)
        let queue = MeetingTitlesQueue(host: host, environment: .init(
            isEnabled: { controls.isEnabled },
            isBusy: { false },
            sleep: { _ in try? await Task.sleep(for: .milliseconds(2)) }
        ))
        var results: [MeetingTitlesJobResult] = []
        queue.onJobFinished = { _, result in results.append(result) }
        queue.enqueue(MeetingTitlesJob(transcriptURL: url, titleRule: .fromFile))
        await queue.waitUntilIdle()
        assertEqual(results, [.cancelled])
        assertEqual(queue.pending.count, 0, "off: the meeting is not queued again")
        assertEqual(try? String(contentsOf: url, encoding: .utf8), before, "nothing written after the switch went off")
        assertEqual(host.events.last, "stop")
    }

    await runSuite("Every enable and every launch rescans, so meetings saved while off get labeled") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "meeting-titles-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let models = directory.appendingPathComponent("models", isDirectory: true)
        let store = MeetingTitlesModelStore(asset: tinyInstalledAsset, rootDirectory: models, fetcher: NeverFetcher())
        try? FileManager.default.createDirectory(at: store.modelDirectory, withIntermediateDirectories: true)
        try? Data("GGUF1234".utf8).write(to: store.modelURL)
        let meetings = directory.appendingPathComponent("meetings", isDirectory: true)
        try? FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
        func meeting(_ name: String) -> URL {
            MeetingTitlesFixtures.writeMeeting(
                MeetingTitlesFixtures.meetingMarkdown(title: "Meeting with Priya and Marcus"), named: name, in: meetings
            )
        }
        func isLabeled(_ url: URL) -> Bool {
            TranscriptFrontmatter.values(in: (try? String(contentsOf: url, encoding: .utf8)) ?? "")?["ai_summary_version"] == "1"
        }
        let changed = ChangedFiles()
        let host = FakeTitlesHost()
        let controller = MeetingTitlesController(
            store: store, host: host, defaults: defaults, meetingsDirectory: { meetings },
            onMeetingChanged: { changed.names.append($0.lastPathComponent) }
        )
        assertEqual(controller.modelStatus, .ready)
        let first = meeting("first.md")
        controller.setEnabled(true)
        await controller.waitUntilIdle()
        assertTrue(isLabeled(first))
        assertEqual(changed.names, ["first.md"], "Home is told the meeting changed")

        controller.setEnabled(false)
        let whileOff = meeting("while-off.md")
        controller.noteSavedMeeting(at: whileOff, title: "Meeting with Priya and Marcus")
        await controller.waitUntilIdle()
        assertFalse(isLabeled(whileOff), "off: nothing runs")
        controller.setEnabled(true)
        await controller.waitUntilIdle()
        assertTrue(isLabeled(whileOff), "turning it back on picks it up")

        let beforeRelaunch = meeting("before-relaunch.md")
        let relaunched = MeetingTitlesController(store: store, host: host, defaults: defaults, meetingsDirectory: { meetings })
        assertTrue(relaunched.isEnabled)
        relaunched.launch()
        await relaunched.waitUntilIdle()
        assertTrue(isLabeled(beforeRelaunch), "a launch rescans too")

        // An untouched import is the app's title; only the import's own name counts.
        func titled(_ name: String, _ title: String) -> URL {
            MeetingTitlesFixtures.writeMeeting(
                MeetingTitlesFixtures.meetingMarkdown(title: title, extraFrontmatter: ["imported_at: 2026-03-04T10:00:00Z"]),
                named: name, in: meetings
            )
        }
        let imported = titled("import.md", "Voice memo 42")
        relaunched.noteSavedMeeting(at: imported, title: "Voice memo 42", origin: .importedFile)
        await relaunched.waitUntilIdle()
        let importValues = TranscriptFrontmatter.values(in: (try? String(contentsOf: imported, encoding: .utf8)) ?? "") ?? [:]
        assertEqual(importValues["ai_title"], "Vendor contract renewal", "an untouched import is replaceable")
        assertNil(importValues["title_set_by_user"])

        // A title the restyle just generated is the app's; one it kept isn't.
        let generated = titled("generated.md", "Weekly thing")
        relaunched.noteSavedMeeting(at: generated, title: "Weekly thing", titleWasGenerated: true)
        let kept = titled("kept.md", "Weekly thing two")
        relaunched.noteSavedMeeting(at: kept, title: "Weekly thing two", titleWasGenerated: false)
        await relaunched.waitUntilIdle()
        assertNotNil(TranscriptFrontmatter.values(in: (try? String(contentsOf: generated, encoding: .utf8)) ?? "")?["ai_title"])
        let keptValues = TranscriptFrontmatter.values(in: (try? String(contentsOf: kept, encoding: .utf8)) ?? "") ?? [:]
        assertNil(keptValues["ai_title"], "no evidence: the title stays")
        assertNil(keptValues["title_set_by_user"], "and no mark is inferred")
    }

    await runSuite("Turning the feature off clears the queue and stops nothing new from starting") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "meeting-titles-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = FakeTitlesHost()
        let store = MeetingTitlesModelStore(asset: .meetingTitles, rootDirectory: directory.appendingPathComponent("models"), fetcher: NeverFetcher())
        let controller = MeetingTitlesController(store: store, host: host, defaults: defaults, meetingsDirectory: { directory })
        assertFalse(controller.isEnabled, "off when this Mac doesn't start with it on")
        let url = MeetingTitlesFixtures.writeMeeting(MeetingTitlesFixtures.meetingMarkdown(), named: "a.md", in: directory)
        controller.noteSavedMeeting(at: url, title: "Meeting with Priya")
        await controller.queue.waitUntilIdle()
        assertEqual(host.events, [], "off: a save never reaches the engine")
        assertEqual(controller.modelStatus, .notDownloaded)
    }

    await runSuite("A new meeting's titles helper waits while memory is tight, then starts once it frees up") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "meeting-titles-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = installedTinyStore(in: directory)
        let meetings = directory.appendingPathComponent("meetings", isDirectory: true)
        try? FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
        let clock = TitlesTestClock()
        let host = FakeTitlesHost(clock: clock)
        let memory = FreeMemory(3 * gigabyte)
        let controller = MeetingTitlesController(
            store: store, host: host, defaults: defaults, meetingsDirectory: { meetings },
            memorySample: { memory.sample },
            queueEnvironment: { controller in
                MeetingTitlesQueue.Environment(
                    isEnabled: { [weak controller] in controller?.canRunJobs ?? false },
                    isBusy: { false },
                    sleep: { [weak controller] interval in
                        // The running job's watcher moves nothing; only the
                        // queue's own waits pass time (see `queueOnlySleep`).
                        guard interval != TitlesTestClock.parkedWatcherPoll else {
                            return await clock.queueOnlySleep(interval)
                        }
                        // Memory frees up a while after the call ended.
                        memory.noteStarts(host.startCount)
                        let current = controller
                        let activity = await MainActor.run { current.map { "\($0.activity)" } ?? "" }
                        memory.noteActivity(activity)
                        if clock.now >= 1_000 + 60 { memory.bytes = 10 * gigabyte }
                        await clock.sleep(interval)
                    },
                    now: { clock.now },
                    runningPollInterval: TitlesTestClock.parkedWatcherPoll
                )
            }
        )
        let url = MeetingTitlesFixtures.writeMeeting(
            MeetingTitlesFixtures.meetingMarkdown(title: "Meeting with Priya and Marcus"), named: "call.md", in: meetings
        )
        controller.setEnabled(true)
        controller.noteSavedMeeting(at: url, title: "Meeting with Priya and Marcus")
        await controller.waitUntilIdle()
        assertTrue(memory.startsSeenWhileHeld.contains(0), "the queue waited with no helper running")
        assertTrue(memory.activitiesSeen.contains("waitingForMemory"), "Settings said it was waiting for memory")
        assertTrue((host.startTimes.first ?? 0) >= 1_000 + 60, "no helper start while only 3 GB was free")
        assertEqual(host.startCount, 1, "the helper starts once memory frees up")
        controller.setEnabled(false)
    }

    await runSuite("A held meeting goes back in the queue: a newer save goes first, and a rename meanwhile is what gets labeled") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "meeting-titles-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = installedTinyStore(in: directory)
        let meetings = directory.appendingPathComponent("meetings", isDirectory: true)
        try? FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
        let first = MeetingTitlesFixtures.writeMeeting(
            MeetingTitlesFixtures.meetingMarkdown(title: "Meeting with Priya and Marcus"), named: "first.md", in: meetings
        )
        let second = MeetingTitlesFixtures.writeMeeting(
            MeetingTitlesFixtures.meetingMarkdown(title: "Meeting with Priya and Marcus"), named: "second.md", in: meetings
        )
        let clock = TitlesTestClock()
        let host = FakeTitlesHost(clock: clock)
        let memory = FreeMemory(3 * gigabyte)
        let changed = ChangedFiles()
        let events = HeldEvents()
        let controller = MeetingTitlesController(
            store: store, host: host, defaults: defaults, meetingsDirectory: { meetings },
            onMeetingChanged: { changed.names.append($0.lastPathComponent) },
            memorySample: { memory.sample },
            queueEnvironment: { controller in
                MeetingTitlesQueue.Environment(
                    isEnabled: { [weak controller] in controller?.canRunJobs ?? false },
                    isBusy: { false },
                    sleep: { [weak controller] interval in
                        // The running job's watcher moves nothing and fires
                        // nothing: the hold below has to be the queue's own
                        // wait after the deferral, not a watcher poll that
                        // runs (and frees memory) before the job reaches it.
                        guard interval != TitlesTestClock.parkedWatcherPoll else {
                            return await clock.queueOnlySleep(interval)
                        }
                        if events.fireOnce() {
                            // While the first meeting is held: Marcus is renamed in
                            // it, and a newer meeting is saved.
                            let raw = (try? String(contentsOf: first, encoding: .utf8)) ?? ""
                            try? raw.replacingOccurrences(of: "Marcus", with: "Dana").write(to: first, atomically: true, encoding: .utf8)
                            await MainActor.run {
                                controller?.noteSavedMeeting(at: second, title: "Meeting with Priya and Marcus")
                            }
                        }
                        if clock.now >= 1_000 + 60 { memory.bytes = 10 * gigabyte }
                        await clock.sleep(interval)
                    },
                    now: { clock.now },
                    runningPollInterval: TitlesTestClock.parkedWatcherPoll
                )
            }
        )
        controller.setEnabled(true)
        controller.noteSavedMeeting(at: first, title: "Meeting with Priya and Marcus")
        await controller.waitUntilIdle()
        assertEqual(changed.names, ["second.md", "first.md"], "the newer meeting is labeled first once memory frees up")
        let raw = (try? String(contentsOf: first, encoding: .utf8)) ?? ""
        let values = TranscriptFrontmatter.values(in: raw) ?? [:]
        assertEqual(values["ai_summary_speakers"],
                    MeetingTitlesSpeakers.fingerprint(of: MeetingTitlesTranscript.turns(fromMeetingMarkdown: raw)),
                    "labeled from the renamed file, not the copy read before the hold")
        controller.setEnabled(false)
    }

    await runSuite("A label isn't written when the transcript changed while the model was reading it") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for edit in ["rename", "text"] {
            let url = MeetingTitlesFixtures.writeMeeting(
                MeetingTitlesFixtures.meetingMarkdown(title: "Meeting with Priya and Marcus"), named: "\(edit).md", in: directory
            )
            let engine = FakeTitlesEngine()
            engine.onChatStarted = {
                // A rename, or a text fix that keeps every name.
                let raw = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                let edited = edit == "rename"
                    ? raw.replacingOccurrences(of: "Marcus", with: "Dana")
                    : raw.replacingOccurrences(of: "slow last quarter", with: "slow in the spring")
                try? edited.write(to: url, atomically: true, encoding: .utf8)
            }
            let result = await MeetingTitlesJobRunner.run(
                MeetingTitlesJob(transcriptURL: url, titleRule: .appMade("Meeting with Priya and Marcus")),
                host: FakeTitlesHost(engine: engine)
            )
            assertEqual(result, .transcriptChanged, "\(edit): the stale label is dropped and the job says why")
            let values = TranscriptFrontmatter.values(in: (try? String(contentsOf: url, encoding: .utf8)) ?? "") ?? [:]
            assertNil(values["ai_summary_version"], "\(edit): nothing written, so the recheck still runs")
        }
    }

    await runSuite("The helper isn't spawned when memory fills up while its model is being checked") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "meeting-titles-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        // A stand-in helper that would only sleep; it must never run.
        let helper = directory.appendingPathComponent("helper.sh")
        try? "#!/bin/sh\nsleep 30\n".write(to: helper, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let memory = FreeMemory(10 * gigabyte)
        let server = MeetingTitlesLlamaServer(
            configuration: .init(
                helperURL: helper,
                port: (18_900...18_999).first(where: MeetingTitlesLlamaServer.portIsFree) ?? 18_961,
                requiresBundleSeal: false
            ),
            openModel: {
                // The model's checksum runs here; memory fills up meanwhile.
                memory.bytes = 3 * gigabyte
                guard let handle = FileHandle(forReadingAtPath: "/dev/null") else { throw MeetingTitlesEngineError.helperMissing }
                return handle
            }
        )
        let controller = MeetingTitlesController(
            store: installedTinyStore(in: directory), host: server, defaults: defaults,
            meetingsDirectory: { directory }, memorySample: { memory.sample }
        )
        assertTrue(await controller.prepareHelperStart(), "room before the start")
        var error: MeetingTitlesEngineError?
        do { _ = try await server.start() } catch let thrown as MeetingTitlesEngineError { error = thrown } catch {}
        assertEqual(error, .deferred, "the start is deferred, not failed")
        assertFalse(server.isRunning, "nothing was spawned")
    }

    await runSuite("Memory pressure holds a helper start; a helper that yields first counts as freed") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "meeting-titles-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = FreeMemory(10 * gigabyte)
        let controller = MeetingTitlesController(
            store: installedTinyStore(in: directory), host: FakeTitlesHost(), defaults: defaults,
            meetingsDirectory: { directory }, memorySample: { memory.sample }
        )
        assertTrue(await controller.prepareHelperStart())
        await controller.noteMemoryPressure(.warning)
        assertFalse(await controller.prepareHelperStart(), "a warning holds new starts, not only the rescan")
        await controller.noteMemoryPressure(.normal)
        assertTrue(await controller.prepareHelperStart())
        memory.bytes = 3 * gigabyte
        var yields = 0
        controller.beforeServerStart = {
            yields += 1
            memory.bytes = 9 * gigabyte  // the idle dictation helper stopped and gave its memory back
            return true
        }
        assertFalse(await controller.prepareHelperStart())
        assertEqual(yields, 0, "a helper that couldn't make room anyway isn't stopped for nothing")
        controller.memoryFreedByYield = { 6 * gigabyte }
        assertTrue(await controller.prepareHelperStart(), "stopping it makes room: it's asked to, and memory is checked again")
        assertEqual(yields, 1)
        memory.bytes = 3 * gigabyte
        controller.beforeServerStart = { yields += 1; return true }  // stops, but memory stays tight
        assertFalse(await controller.prepareHelperStart(), "checked again after the yield")
        controller.beforeServerStart = { false }
        memory.bytes = 10 * gigabyte
        assertFalse(await controller.prepareHelperStart(), "another helper still running holds the start")
    }

    await runSuite("The live pressure level beats a merged or missed pressure event") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "meeting-titles-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var level: MeetingTitlesMemoryAdmission.PressureLevel = .warning
        let controller = MeetingTitlesController(
            store: installedTinyStore(in: directory), host: FakeTitlesHost(), defaults: defaults,
            meetingsDirectory: { directory }, memorySample: { FreeMemory(10 * gigabyte).sample },
            pressureLevel: { level }
        )
        assertFalse(await controller.prepareHelperStart(), "warning right now: no start, with no event seen")
        level = .normal
        // A warning and the normal after it arrive as one event.
        await controller.noteMemoryPressure([.warning, .normal])
        assertTrue(await controller.prepareHelperStart(), "the system is back to normal, so the start goes ahead")
        level = .critical
        assertFalse(await controller.prepareHelperStart())
    }

    runSuite("Room counts free, purgeable and file-cache memory, never apps' own") {
        typealias Admission = MeetingTitlesMemoryAdmission
        func room(_ bytes: UInt64) -> Bool {
            Admission.hasRoomToStart(underMemoryPressure: false, sample: .init(reclaimableBytes: bytes))
        }
        assertFalse(room(4 * gigabyte), "4 GB waits: the helper alone holds about 3.4 GB")
        assertTrue(room(6 * gigabyte))
        assertFalse(Admission.hasRoomToStart(underMemoryPressure: true, sample: .init(reclaimableBytes: 64 * gigabyte)))
        assertTrue(Admission.hasRoomToStart(underMemoryPressure: false, sample: nil), "a system that won't say holds nothing")
        // 16 KB pages; speculative pages sit in both the free and file-backed counts.
        let sample = Admission.sample(
            freePages: 100, speculativePages: 20, fileBackedPages: 300, purgeablePages: 10, pageSize: 16_384
        )
        assertEqual(sample.reclaimableBytes, (80 + 300 + 10) * 16_384)
        assertEqual(Admission.PressureLevel(sysctlValue: 1), .normal)
        assertEqual(Admission.PressureLevel(sysctlValue: 2), .warning)
        assertEqual(Admission.PressureLevel(sysctlValue: 4), .critical)
        assertNotNil(Admission.sampleNow(), "this Mac reports its memory")
        assertNotNil(Admission.pressureLevelNow(), "and its pressure level")
    }

    await runSuite("A held newest save keeps its place when a recheck of it was queued behind older meetings") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let older = MeetingTitlesFixtures.writeMeeting(MeetingTitlesFixtures.meetingMarkdown(), named: "older.md", in: directory)
        let newest = MeetingTitlesFixtures.writeMeeting(MeetingTitlesFixtures.meetingMarkdown(), named: "newest.md", in: directory)
        let clock = TitlesTestClock()
        let host = FakeTitlesHost(clock: clock)
        var queue: MeetingTitlesQueue?
        var attempts = 0
        queue = MeetingTitlesQueue(host: host, environment: .init(
            isEnabled: { true },
            isBusy: { false },
            sleep: { await clock.sleep($0) },
            now: { clock.now },
            beforeEngineStart: {
                attempts += 1
                guard attempts == 1 else { return true }
                // The audio was recompressed meanwhile: a recheck of the
                // running meeting lands behind the older one.
                queue?.enqueueBackfill([MeetingTitlesJob(transcriptURL: newest, titleRule: .fromFile)])
                return false
            }
        ))
        var order: [String] = []
        queue?.onJobFinished = { job, result in
            if result == .written { order.append(job.transcriptURL.lastPathComponent) }
        }
        queue?.enqueue(MeetingTitlesJob(transcriptURL: older, titleRule: .appMade("Meeting with Priya")))
        queue?.enqueue(MeetingTitlesJob(transcriptURL: newest, titleRule: .appMade("Meeting with Priya")))
        await queue?.waitUntilIdle()
        assertEqual(order, ["newest.md", "older.md"], "the newest save still goes first")
    }

    await runSuite("beforeEngineStart returning false keeps the queue waiting instead of starting a second helper") {
        let directory = MeetingTitlesFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = MeetingTitlesFixtures.writeMeeting(MeetingTitlesFixtures.meetingMarkdown(), named: "a.md", in: directory)
        let clock = TitlesTestClock()
        let host = FakeTitlesHost(clock: clock)
        var attempts = 0
        let queue = MeetingTitlesQueue(host: host, environment: .init(
            isEnabled: { true },
            isBusy: { false },
            sleep: { await clock.queueOnlySleep($0) },
            now: { clock.now },
            runningPollInterval: TitlesTestClock.parkedWatcherPoll,
            beforeEngineStart: {
                attempts += 1
                // First attempt reports dictation helper is still busy; second attempt yields cleanly.
                return attempts >= 2
            }
        ))
        queue.enqueue(MeetingTitlesJob(transcriptURL: url, titleRule: .appMade("Meeting with Priya")))
        await queue.waitUntilIdle()

        assertEqual(attempts, 2, "queue retries beforeEngineStart after waiting out quiet period")
        assertEqual(host.events, ["start", "stop"], "engine starts only after beforeEngineStart returns true")
        assertTrue((host.startTimes.first ?? 0) >= 1_000 + 45, "returning false from beforeEngineStart restarts quiet period")
    }
}

private let gigabyte: UInt64 = 1_073_741_824

private func installedTinyStore(in directory: URL) -> MeetingTitlesModelStore {
    let store = MeetingTitlesModelStore(
        asset: tinyInstalledAsset, rootDirectory: directory.appendingPathComponent("models", isDirectory: true),
        fetcher: NeverFetcher()
    )
    try? FileManager.default.createDirectory(at: store.modelDirectory, withIntermediateDirectories: true)
    try? Data("GGUF1234".utf8).write(to: store.modelURL)
    return store
}

/// Fires once, the first time the queue waits.
private final class HeldEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func fireOnce() -> Bool { lock.withLock { defer { fired = true }; return !fired } }
}

/// Free memory a test moves; read from the queue's sleep seam.
private final class FreeMemory: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64
    private var starts: [Int] = []
    init(_ bytes: UInt64) { value = bytes }
    var bytes: UInt64 {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
    var sample: MeetingTitlesMemoryAdmission.Sample { .init(reclaimableBytes: bytes) }
    var startsSeenWhileHeld: [Int] { lock.withLock { starts } }
    private var activities: [String] = []
    var activitiesSeen: [String] { lock.withLock { activities } }
    func noteActivity(_ activity: String) { lock.withLock { activities.append(activity) } }
    func noteStarts(_ count: Int) { lock.withLock { starts.append(count) } }
}

@MainActor
private final class ChangedFiles {
    var names: [String] = []
}

/// A model "installed" as 8 bytes so the controller sees it as ready.
private let tinyInstalledAsset = MeetingTitlesModelAsset(
    identifier: "tiny", repository: "example/tiny", revision: "abc", fileName: "tiny.gguf",
    expectedBytes: 8, sha256: String(repeating: "0", count: 64)
)

/// Drives the running-job tests: the first chat makes the app busy; the
/// busy wait frees it again and lets the next chat answer.
private final class RunningJobControls: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false
    private var enabled = true
    private var started = 0
    private var polls = 0

    var isBusy: Bool { lock.withLock { busy } }
    var isEnabled: Bool { lock.withLock { enabled } }

    func chatStarted(engine: FakeTitlesEngine) {
        lock.withLock {
            started += 1
            if started == 1 { busy = true }
        }
    }

    func busyPoll(engine: FakeTitlesEngine) {
        let free: Bool = lock.withLock {
            polls += 1
            if polls >= 2 { busy = false }
            return !busy
        }
        if free { engine.blockChat = false }
    }

    func turnOff() { lock.withLock { enabled = false } }
}

/// Busy for the first three polls, then free.
private final class BusyState: @unchecked Sendable {
    private let lock = NSLock()
    private var polls = 0

    var isBusy: Bool { lock.withLock { polls < 3 } }

    func poll() { lock.withLock { polls += 1 } }
}

/// A fetcher that must never be called.
private struct NeverFetcher: MeetingTitlesModelFetching {
    func fetch(
        _ request: URLRequest,
        onResponse: @escaping @Sendable (Int, [String: String]) throws -> Void,
        onData: @escaping @Sendable (Data) throws -> Void
    ) async throws {
        throw MeetingTitlesModelFailure.offline
    }
}
