import Foundation

func testAgentActivityPresentation() {
    // A fixed zone and locale so every phrase is the same on any Mac.
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/Chicago")!
    let locale = Locale(identifier: "en_US")
    // 2026-12-09 10:50 in Chicago.
    let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 10, minute: 50))!

    func entry(
        _ tool: String,
        client: String? = "claude-code",
        summary: String? = nil,
        count: Int? = nil,
        captures: [AgentActivityEntry.Capture] = [],
        failed: Bool = false,
        minutesAgo: Double = 8
    ) -> AgentActivityEntry {
        AgentActivityEntry(
            at: now.addingTimeInterval(-minutesAgo * 60),
            client: client,
            tool: tool,
            summary: summary,
            resultCount: count,
            captures: captures,
            failed: failed
        )
    }

    runSuite("Client names from the MCP handshake map to the tools on the page") {
        assertEqual(AgentActivityPresentation.agent(forClientName: "claude-code"), .claudeCode)
        assertEqual(AgentActivityPresentation.agent(forClientName: "Claude Code"), .claudeCode)
        assertEqual(AgentActivityPresentation.agent(forClientName: "claude-ai"), .claudeDesktop)
        assertEqual(AgentActivityPresentation.agent(forClientName: "codex-mcp-client"), .codex)
        assertEqual(AgentActivityPresentation.agent(forClientName: "cursor-vscode"), .cursor)
        assertNil(AgentActivityPresentation.agent(forClientName: "some-other-host"))
        assertNil(AgentActivityPresentation.agent(forClientName: nil))
        assertEqual(AgentActivityPresentation.clientName(for: entry("status", client: "some-other-host")), "some-other-host")
        assertEqual(AgentActivityPresentation.clientName(for: entry("status", client: nil)), "An AI tool")
        assertEqual(AgentActivityPresentation.clientName(for: entry("status", client: "claude-code")), "Claude Code")
    }

    runSuite("Last used is each known tool's newest call, and reads as a short age") {
        let entries = [
            entry("search", client: "claude-ai", minutesAgo: 120),
            entry("search", client: "claude-code", minutesAgo: 4),
            entry("status", client: "claude-code", minutesAgo: 30),
            entry("status", client: "unknown-host", minutesAgo: 1),
        ]
        let lastUsed = AgentActivityPresentation.lastUsed(in: entries)
        assertEqual(lastUsed.count, 2, "unknown hosts have no row to attach to")
        assertEqual(
            AgentActivityPresentation.usedLabel(since: lastUsed[.claudeCode]!, now: now),
            "used 4m ago"
        )
        assertEqual(
            AgentActivityPresentation.usedLabel(since: lastUsed[.claudeDesktop]!, now: now),
            "used 2h ago"
        )
        assertEqual(AgentActivityPresentation.usedLabel(since: now.addingTimeInterval(-20), now: now), "used just now")
        assertEqual(AgentActivityPresentation.usedLabel(since: now.addingTimeInterval(-3 * 86_400), now: now), "used 3d ago")
        assertEqual(AgentActivityPresentation.usedLabel(since: now.addingTimeInterval(60), now: now), "used just now", "a clock skew never reads as the future")
    }

    runSuite("A search row names what was asked and what came back") {
        let search = entry(
            "search",
            summary: "pricing decision",
            count: 2,
            captures: [
                .init(kind: "meeting", name: "Pricing review"),
                .init(kind: "meeting", name: "Weekly sync"),
            ]
        )
        assertEqual(AgentActivityPresentation.title(for: search), "Searched “pricing decision”")
        assertEqual(AgentActivityPresentation.detail(for: search), "Returned 2 meetings · Pricing review, Weekly sync")

        let mixed = entry(
            "search",
            summary: "dana",
            count: 5,
            captures: [
                .init(kind: "meeting", name: "1:1"),
                .init(kind: "meeting", name: "Kickoff"),
                .init(kind: "dictation", name: "Dictations_2026-11-30"),
            ]
        )
        assertEqual(AgentActivityPresentation.detail(for: mixed), "Returned 5 captures · 1:1, Kickoff +3 more",
                    "past the captures the log kept, the row says how many, not which kinds")

        let kinds = entry(
            "recent_context",
            summary: "today",
            count: 3,
            captures: [
                .init(kind: "meeting", name: "Standup"),
                .init(kind: "dictation", name: "Dictations_2026-12-09"),
                .init(kind: "dictation", name: "Dictations_2026-12-08"),
            ]
        )
        assertEqual(AgentActivityPresentation.title(for: kinds), "Recent context · today")
        assertEqual(AgentActivityPresentation.detail(for: kinds, calendar: calendar, locale: locale), "Returned 1 meeting, 2 dictation days · Standup, Dec 9 +1 more")
    }

    runSuite("A read row names the capture, a miss says nothing matched, a failure says so") {
        let read = entry("read_meeting", summary: "2026-11-30_Q4-Pricing-Sync", count: 1, captures: [.init(kind: "meeting", name: "Q4 Pricing Sync")])
        assertEqual(AgentActivityPresentation.title(for: read), "Read a meeting")
        assertEqual(AgentActivityPresentation.detail(for: read), "Q4 Pricing Sync")

        let day = entry("read_dictation", count: 1, captures: [.init(kind: "dictation", name: "Dictations_2026-11-30")])
        assertEqual(AgentActivityPresentation.detail(for: day, calendar: calendar, locale: locale), "Nov 30")

        let miss = entry("search", summary: "zzz", count: 0)
        assertEqual(AgentActivityPresentation.detail(for: miss), "Nothing matched")

        let failed = entry("read_meeting", failed: true)
        assertEqual(AgentActivityPresentation.detail(for: failed), "Didn't go through")

        assertNil(AgentActivityPresentation.detail(for: entry("status")), "a status check returns no captures")
        assertEqual(AgentActivityPresentation.title(for: entry("status")), "Checked what's available")
        assertEqual(AgentActivityPresentation.title(for: entry("who_is", summary: "Dana")), "Asked who is “Dana”")
        assertEqual(AgentActivityPresentation.title(for: entry("list_dictations", summary: "last week")), "Listed dictations · last week")
        assertEqual(AgentActivityPresentation.title(for: entry("search")), "Searched your captures")
        assertEqual(
            AgentActivityPresentation.title(for: entry("add_dictionary_words", summary: "2 words")),
            "Suggested dictionary words · 2 words"
        )
    }

    runSuite("The page lists the newest ten calls") {
        let entries = (0..<14).map { entry("search", summary: "q\($0)", minutesAgo: Double($0)) }
        let rows = AgentActivityPresentation.rows(from: entries)
        assertEqual(rows.count, 10)
        assertEqual(rows.first?.title, "Searched “q0”")
        assertEqual(Set(rows.map(\.id)).count, 10, "every row has its own id")
        assertEqual(AgentActivityPresentation.rows(from: []), [])
    }

    runSuite("Times read as a clock today, Yesterday, then a short date") {
        // Newer macOS puts a narrow no-break space before AM/PM; compare with a plain one.
        let clock = AgentActivityPresentation.timeLabel(now.addingTimeInterval(-8 * 60), now: now, calendar: calendar, locale: locale)
            .replacingOccurrences(of: "\u{202F}", with: " ")
        assertEqual(clock, "10:42 AM")
        assertEqual(
            AgentActivityPresentation.timeLabel(now.addingTimeInterval(-24 * 3_600), now: now, calendar: calendar, locale: locale),
            "Yesterday"
        )
        assertEqual(
            AgentActivityPresentation.timeLabel(now.addingTimeInterval(-6 * 86_400), now: now, calendar: calendar, locale: locale),
            "Dec 3"
        )
    }

    runSuite("The status line counts tools and searchable sources and ends with the promise") {
        assertEqual(
            AgentSourcePresentation.statusLine(connectedCount: 2, searchableSourceCount: 3),
            "2 connected · 3 sources searchable · nothing leaves this Mac"
        )
        assertEqual(
            AgentSourcePresentation.statusLine(connectedCount: 0, searchableSourceCount: 1),
            "0 connected · 1 source searchable · nothing leaves this Mac"
        )
        assertEqual(AgentSourcePresentation.statusLineWhileLoading, "Nothing leaves this Mac")
    }

    runSuite("A source's date range reads as short dates, today, and the year only when it isn't this one") {
        func range(_ first: String?, _ last: String?) -> String? {
            AgentSourcePresentation.rangeLabel(firstDay: first, lastDay: last, now: now, calendar: calendar, locale: locale)
        }
        assertEqual(range("2026-08-03", "2026-12-09"), "Aug 3 – today")
        assertEqual(range("2026-08-03", "2026-11-30"), "Aug 3 – Nov 30")
        assertEqual(range("2025-12-28", "2026-11-30"), "Dec 28, 2025 – Nov 30")
        assertEqual(range("2026-11-30", "2026-11-30"), "Nov 30")
        assertEqual(range("2026-12-09", "2026-12-09"), "today")
        assertEqual(range("2026-08-03", nil), "Aug 3", "a missing end reads as the first day")
        assertNil(range(nil, nil))
        assertNil(range("not a day", "2026-11-30"))
        assertTrue(AgentSourcePresentation.isDay("2026-11-30"))
        assertFalse(AgentSourcePresentation.isDay("2026-11-3"))
        assertFalse(AgentSourcePresentation.isDay(""))
    }

    runSuite("Source cards show the count and range, Off when hidden, and an honest unit") {
        func card(
            _ kind: AgentSourcePresentation.Kind,
            enabled: Bool = true,
            loaded: Bool = true,
            facts: AgentSourcePresentation.Facts,
            capture: Bool = false
        ) -> AgentSourcePresentation.Card {
            AgentSourcePresentation.card(
                kind: kind, enabled: enabled, hasLoaded: loaded, facts: facts, captureEnabled: capture,
                now: now, calendar: calendar, locale: locale
            )
        }
        let meetings = AgentSourcePresentation.Facts(fileCount: 142, firstDay: "2026-08-03", lastDay: "2026-12-09")
        assertEqual(card(.meetings, facts: meetings), .init(headline: "142", caption: "meetings · Aug 3 – today"))
        assertEqual(
            card(.meetings, facts: .init(fileCount: 1, firstDay: "2026-11-30", lastDay: "2026-11-30")),
            .init(headline: "1", caption: "meeting · Nov 30")
        )

        let dictations = AgentSourcePresentation.Facts(fileCount: 40, entryCount: 1_204, firstDay: "2026-07-19", lastDay: "2026-12-09")
        assertEqual(card(.dictations, facts: dictations), .init(headline: "1,204", caption: "dictations · Jul 19 – today"))
        let unknownEntries = AgentSourcePresentation.Facts(fileCount: 40, entryCount: nil, firstDay: "2026-07-19", lastDay: "2026-12-09")
        assertEqual(
            card(.dictations, facts: unknownEntries),
            .init(headline: "40", caption: "days of dictation · Jul 19 – today"),
            "without entry counts the card counts day files and says so"
        )

        assertEqual(card(.meetings, enabled: false, facts: meetings), .init(headline: "Off", caption: "Hidden from agents"))
        assertEqual(
            card(.writing, enabled: false, facts: .init()),
            .init(headline: "Off", caption: "Opt-in · saves what you type")
        )
        assertEqual(card(.writing, enabled: false, facts: .init(fileCount: 3), capture: false).caption, "Hidden from agents")
        assertEqual(card(.meetings, loaded: false, facts: .init()), .init(headline: "…", caption: "Checking your files"))
        assertEqual(card(.meetings, facts: .init()), .init(headline: "0", caption: "None yet"))
        assertEqual(card(.writing, facts: .init()), .init(headline: "0", caption: "Nothing saved yet"))
        assertEqual(
            card(.writing, facts: .init(fileCount: 2, entryCount: 9, firstDay: "2026-12-01", lastDay: "2026-12-09")),
            .init(headline: "9", caption: "writing entries · Dec 1 – today")
        )
    }
    runSuite("The app reads what the helper writes, keeps the newest 200, and Clear deletes the file") {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-activity-app-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = AgentActivityLog.fileURL(supportRoot: root)

        // A line exactly as transcripted-mcp writes it.
        let helperLine = #"{"at":"2026-12-09T12:18:11Z","captures":[{"kind":"meeting","name":"Q4 Pricing Sync"}],"client":"claude-code","count":1,"failed":false,"summary":"pricing decision","tool":"search","v":1}"#
        try? (helperLine + "\nnot a line\n").write(to: url, atomically: true, encoding: .utf8)
        let read = AgentActivityLog.read(from: url)
        assertEqual(read.count, 1, "a broken line is skipped, not fatal")
        assertEqual(read.first?.client, "claude-code")
        assertEqual(read.first?.captures.first?.name, "Q4 Pricing Sync")
        assertEqual(read.first?.at, Date(timeIntervalSince1970: 1_796_818_691))

        for index in 0..<(AgentActivityLog.maxEntries + 5) {
            try? AgentActivityLog.append(AgentActivityEntry(at: Date(), tool: "status", summary: "n\(index)"), to: url)
        }
        assertEqual(AgentActivityLog.read(from: url).count, AgentActivityLog.maxEntries)

        try? AgentActivityLog.clear(at: url)
        assertFalse(FileManager.default.fileExists(atPath: url.path))
        assertEqual(AgentActivityLog.read(from: url), [])
    }
}
