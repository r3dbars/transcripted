import Foundation

/// Words and rows for the Agents page's "Recent agent activity" list and the
/// per-tool "used 4m ago" line. Pure, so every phrase is testable. The data is
/// the local `AgentActivityLog` the MCP helper writes; nothing here is analytics
/// and none of it leaves this Mac.
enum AgentActivityPresentation {
    /// How many calls the page shows; the log itself keeps more.
    static let visibleRowLimit = 10

    struct Row: Identifiable, Equatable {
        let id: String
        /// Who asked: a known tool's name, the client's own name, or "An AI tool".
        let client: String
        /// What was asked: "Searched “pricing”".
        let title: String
        /// What came back: "Read 2 meetings · Pricing review, Weekly sync".
        let detail: String?
        let at: Date
    }

    // MARK: - Who

    /// The connected tool a client name belongs to. Hosts name themselves
    /// (`claude-ai`, `claude-code`, `codex-mcp-client`, `cursor-vscode`), so
    /// this is a loose match; nil means "some other tool".
    static func agent(forClientName name: String?) -> AgentMCPAgent? {
        guard let lowered = name?.lowercased(), !lowered.isEmpty else { return nil }
        if lowered.contains("claude-code") || lowered.contains("claude code") || lowered.contains("claudecode") {
            return .claudeCode
        }
        if lowered.contains("cursor") { return .cursor }
        if lowered.contains("codex") { return .codex }
        if lowered.contains("claude") { return .claudeDesktop }
        return nil
    }

    static func clientName(for entry: AgentActivityEntry) -> String {
        if let agent = agent(forClientName: entry.client) { return agent.displayName }
        return entry.client ?? "An AI tool"
    }

    /// The newest call of each known tool.
    static func lastUsed(in entries: [AgentActivityEntry]) -> [AgentMCPAgent: Date] {
        var latest: [AgentMCPAgent: Date] = [:]
        for entry in entries {
            guard let agent = agent(forClientName: entry.client) else { continue }
            if let known = latest[agent], known >= entry.at { continue }
            latest[agent] = entry.at
        }
        return latest
    }

    /// "used just now", "used 4m ago", "used 2h ago", "used 3d ago".
    static func usedLabel(since date: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<60: return "used just now"
        case ..<3_600: return "used \(Int(seconds / 60))m ago"
        case ..<86_400: return "used \(Int(seconds / 3_600))h ago"
        default: return "used \(Int(seconds / 86_400))d ago"
        }
    }

    // MARK: - Rows

    static func rows(
        from entries: [AgentActivityEntry],
        limit: Int = visibleRowLimit,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> [Row] {
        entries.prefix(limit).enumerated().map { offset, entry in
            Row(
                id: "\(entry.at.timeIntervalSince1970)-\(offset)-\(entry.tool)",
                client: clientName(for: entry),
                title: title(for: entry),
                detail: detail(for: entry, calendar: calendar, locale: locale),
                at: entry.at
            )
        }
    }

    static func title(for entry: AgentActivityEntry) -> String {
        let summary = entry.summary
        let quoted = summary.map { "“\($0)”" }
        switch entry.tool {
        case "search":
            return quoted.map { "Searched \($0)" } ?? "Searched your captures"
        case "who_is":
            return quoted.map { "Asked who is \($0)" } ?? "Asked who someone is"
        case "recent_context":
            return summary.map { "Recent context · \($0)" } ?? "Recent context"
        case "list_meetings":
            return listTitle("Listed meetings", summary)
        case "list_dictations":
            return listTitle("Listed dictations", summary)
        case "list_writing":
            return listTitle("Listed writing", summary)
        case "read_meeting":
            return "Read a meeting"
        case "read_dictation":
            return "Read a dictation day"
        case "read_writing":
            return "Read a writing day"
        case "status":
            return "Checked what's available"
        case "add_dictionary_words":
            return summary.map { "Suggested dictionary words · \($0)" } ?? "Suggested dictionary words"
        default:
            return "Used \(entry.tool)"
        }
    }

    private static func listTitle(_ base: String, _ summary: String?) -> String {
        summary.map { "\(base) · \($0)" } ?? base
    }

    static func detail(
        for entry: AgentActivityEntry,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String? {
        if entry.failed { return "Didn't go through" }
        guard entry.resultCount != nil else { return nil }
        let reads = entry.tool.hasPrefix("read_")
        if entry.captures.isEmpty {
            return entry.tool == "search" || entry.tool.hasPrefix("list_") || entry.tool == "recent_context" || entry.tool == "who_is"
                ? "Nothing matched"
                : nil
        }
        let names = entry.captures.prefix(2)
            .map { displayName(for: $0, calendar: calendar, locale: locale) }
            .joined(separator: ", ")
        // A read names the one capture; the title already says it was read.
        if reads { return names }
        let more = max(0, (entry.resultCount ?? entry.captures.count) - 2)
        let tail = more > 0 ? "\(names) +\(more) more" : names
        return "Returned \(countPhrase(for: entry)) · \(tail)"
    }

    /// "2 meetings", "1 meeting, 2 dictation days".
    static func countPhrase(for entry: AgentActivityEntry) -> String {
        let total = entry.resultCount ?? entry.captures.count
        let shown = entry.captures.count
        // The log keeps the first few captures; past that, say how many.
        guard total <= shown else { return total == 1 ? "1 capture" : "\(total) captures" }
        let order = ["meeting", "dictation", "writing"]
        var parts: [String] = []
        for kind in order {
            let count = entry.captures.filter { $0.kind == kind }.count
            guard count > 0 else { continue }
            parts.append("\(count) \(noun(for: kind, count: count))")
        }
        return parts.joined(separator: ", ")
    }

    private static func noun(for kind: String, count: Int) -> String {
        switch kind {
        case "dictation": return count == 1 ? "dictation day" : "dictation days"
        case "writing": return count == 1 ? "writing day" : "writing days"
        default: return count == 1 ? "meeting" : "meetings"
        }
    }

    /// A meeting's title, or a day file's date ("Nov 30") when it has one.
    static func displayName(
        for capture: AgentActivityEntry.Capture,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        guard capture.kind != "meeting",
              let range = capture.name.range(of: #"\d{4}-\d{2}-\d{2}"#, options: .regularExpression) else {
            return capture.name
        }
        let day = String(capture.name[range])
        return AgentSourcePresentation.shortDay(day, calendar: calendar, locale: locale) ?? capture.name
    }

    // MARK: - When

    /// "10:42 AM" today, "Yesterday", then "Dec 3".
    static func timeLabel(
        _ date: Date,
        now: Date,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        if calendar.isDate(date, inSameDayAs: now) {
            formatter.timeStyle = .short
            formatter.dateStyle = .none
            return formatter.string(from: date)
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        formatter.setLocalizedDateFormatFromTemplate("MMMd")
        return formatter.string(from: date)
    }
}
