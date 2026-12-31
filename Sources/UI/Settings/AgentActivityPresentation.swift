import Foundation

/// Words and rows for the Agents page's "Recent agent activity" list and the
/// per-tool "used 4m ago" line. Pure, so every phrase is testable. The data is
/// the local `AgentActivityLog` the MCP helper writes; nothing here is analytics
/// and none of it leaves this Mac. The log holds counts, not content.
enum AgentActivityPresentation {
    /// How many calls the page shows; the log itself keeps more.
    static let visibleRowLimit = 10

    struct Row: Identifiable, Equatable {
        let id: String
        /// Who asked: a known tool's name, the client's own name, or "An AI tool".
        let client: String
        /// What was asked: "Searched your captures".
        let title: String
        /// What came back: "Returned 2 meetings, 1 dictation day".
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
        limit: Int = visibleRowLimit
    ) -> [Row] {
        entries.prefix(limit).enumerated().map { offset, entry in
            Row(
                id: "\(entry.at.timeIntervalSince1970)-\(offset)-\(entry.tool)",
                client: clientName(for: entry),
                title: title(for: entry),
                detail: detail(for: entry),
                at: entry.at
            )
        }
    }

    /// The log keeps no search words, names or titles, so titles say what
    /// kind of call it was, plus a checked day or a count when there is one.
    static func title(for entry: AgentActivityEntry) -> String {
        let summary = entry.summary
        let attempted = entry.blocked || entry.failed
        switch entry.tool {
        case "search":
            return "Searched your captures"
        case "who_is":
            return "Asked who someone is"
        case "recent_context":
            return summary.map { "Recent context · \($0)" } ?? "Recent context"
        case "list_meetings":
            return listTitle("Listed meetings", summary)
        case "list_dictations":
            return listTitle("Listed dictations", summary)
        case "list_writing":
            return listTitle("Listed writing", summary)
        case "read_meeting":
            return attempted ? "Tried to read a meeting" : "Read a meeting"
        case "live_transcript":
            return attempted ? "Tried to read a live transcript" : "Checked the live transcript"
        case "read_dictation":
            return attempted ? "Tried to read a dictation day" : "Read a dictation day"
        case "read_writing":
            return attempted ? "Tried to read a writing day" : "Read a writing day"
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

    static func detail(for entry: AgentActivityEntry) -> String? {
        if entry.blocked {
            switch entry.tool {
            case "live_transcript": return "Blocked: check Live Meeting, or Recorded Meetings for a finished call"
            case "read_meeting", "list_meetings": return "Blocked: Recorded Meetings is off"
            default: return "Blocked: check What agents can see"
            }
        }
        if entry.failed { return "Didn't go through" }
        guard let total = entry.resultCount else { return nil }
        // A read's title already says what it read.
        if entry.tool.hasPrefix("read_") || entry.tool == "live_transcript" { return nil }
        guard total > 0 else {
            return entry.tool == "search" || entry.tool.hasPrefix("list_") || entry.tool == "recent_context" || entry.tool == "who_is"
                ? "Nothing matched"
                : nil
        }
        return "Returned \(countPhrase(for: entry))"
    }

    /// "2 meetings", "1 meeting, 2 dictation days".
    static func countPhrase(for entry: AgentActivityEntry) -> String {
        var parts: [String] = []
        for kind in AgentActivityEntry.knownKinds {
            let count = entry.kinds[kind] ?? 0
            guard count > 0 else { continue }
            parts.append("\(count) \(noun(for: kind, count: count))")
        }
        guard parts.isEmpty else { return parts.joined(separator: ", ") }
        let total = entry.resultCount ?? 0
        return total == 1 ? "1 capture" : "\(total) captures"
    }

    private static func noun(for kind: String, count: Int) -> String {
        switch kind {
        case "dictation": return count == 1 ? "dictation day" : "dictation days"
        case "writing": return count == 1 ? "writing day" : "writing days"
        default: return count == 1 ? "meeting" : "meetings"
        }
    }

    // MARK: - When

    /// "10:42 AM" today, "Yesterday", then "Dec 3".
    static func timeLabel(
        _ date: Date,
        now: Date,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return AgentDateFormatters.string(from: date, style: .shortTime, calendar: calendar, locale: locale)
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        return AgentDateFormatters.string(from: date, style: .template("MMMd"), calendar: calendar, locale: locale)
    }
}

/// The Agents page's date formatters, made once per style, calendar and
/// locale instead of on every redraw. Only the main actor's views and pure
/// tests use them; the lock keeps that safe anyway.
enum AgentDateFormatters {
    enum Style: Hashable {
        case shortTime
        case template(String)
    }

    private struct Key: Hashable {
        let style: Style
        let calendar: Calendar
        let locale: Locale
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [Key: DateFormatter] = [:]

    static func string(from date: Date, style: Style, calendar: Calendar, locale: Locale) -> String {
        let key = Key(style: style, calendar: calendar, locale: locale)
        lock.lock()
        defer { lock.unlock() }
        let formatter: DateFormatter
        if let cached = cache[key] {
            formatter = cached
        } else {
            formatter = DateFormatter()
            formatter.locale = locale
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            switch style {
            case .shortTime:
                formatter.timeStyle = .short
                formatter.dateStyle = .none
            case .template(let template):
                formatter.setLocalizedDateFormatFromTemplate(template)
            }
            if cache.count > 32 { cache.removeAll() }
            cache[key] = formatter
        }
        return formatter.string(from: date)
    }
}
