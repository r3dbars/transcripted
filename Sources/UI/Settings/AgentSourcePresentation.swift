import Foundation

/// Words for the Agents page's status line and its "What agents can see"
/// cards. Counts and date ranges come from the search index snapshot the page
/// already loads (`SearchIndexSnapshot`); nothing here scans a folder.
enum AgentSourcePresentation {
    enum Kind: String {
        case meetings
        case dictations
        case writing
    }

    /// What one card needs, already worded.
    struct Card: Equatable {
        /// The big line: "142", "Off".
        let headline: String
        /// The small line under it: "meetings · Aug 3 – today".
        let caption: String
    }

    // MARK: - Status line

    /// "2 connected · 3 sources searchable · nothing leaves this Mac".
    static func statusLine(connectedCount: Int, searchableSourceCount: Int) -> String {
        let sources = searchableSourceCount == 1 ? "1 source" : "\(searchableSourceCount) sources"
        return "\(connectedCount) connected · \(sources) searchable · nothing leaves this Mac"
    }

    /// Before the first load the only claim worth making is the last one.
    static let statusLineWhileLoading = "Nothing leaves this Mac"

    // MARK: - Cards

    struct Facts: Equatable {
        /// Files the index holds for this source (a meeting, or a day file).
        var fileCount = 0
        /// Entries across those files; nil unless every file reported one.
        var entryCount: Int?
        /// Oldest and newest day, `yyyy-MM-dd`.
        var firstDay: String?
        var lastDay: String?
    }

    static func card(
        kind: Kind,
        enabled: Bool,
        hasLoaded: Bool,
        facts: Facts,
        captureEnabled: Bool = false,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> Card {
        guard enabled else {
            return Card(headline: "Off", caption: offCaption(kind: kind, captureEnabled: captureEnabled, hasFiles: facts.fileCount > 0))
        }
        guard hasLoaded else { return Card(headline: "…", caption: "Checking your files") }
        let count: Int
        let unit: String
        switch kind {
        case .meetings:
            count = facts.fileCount
            unit = count == 1 ? "meeting" : "meetings"
        case .dictations:
            count = facts.entryCount ?? facts.fileCount
            unit = facts.entryCount != nil
                ? (count == 1 ? "dictation" : "dictations")
                : (count == 1 ? "day of dictation" : "days of dictation")
        case .writing:
            count = facts.entryCount ?? facts.fileCount
            unit = facts.entryCount != nil
                ? (count == 1 ? "writing entry" : "writing entries")
                : (count == 1 ? "day of writing" : "days of writing")
        }
        guard count > 0 else {
            return Card(headline: "0", caption: kind == .writing ? "Nothing saved yet" : "None yet")
        }
        let headline = count.formatted(.number.locale(locale))
        let range = rangeLabel(firstDay: facts.firstDay, lastDay: facts.lastDay, now: now, calendar: calendar, locale: locale)
        return Card(headline: headline, caption: range.map { "\(unit) · \($0)" } ?? unit)
    }

    private static func offCaption(kind: Kind, captureEnabled: Bool, hasFiles: Bool) -> String {
        switch kind {
        case .writing:
            if captureEnabled { return "Hidden from agents" }
            return hasFiles ? "Hidden from agents" : "Opt-in · saves what you type"
        case .meetings, .dictations:
            return "Hidden from agents"
        }
    }

    // MARK: - Date range

    static func isDay(_ text: String) -> Bool {
        text.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil
    }

    /// "Aug 3 – today", "Aug 3 – Nov 30", "Dec 28, 2025 – Nov 30"; one day
    /// reads as just that day. Nil when there is no valid day.
    static func rangeLabel(
        firstDay: String?,
        lastDay: String?,
        now: Date,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String? {
        guard let firstDay, isDay(firstDay),
              let first = date(fromDay: firstDay, calendar: calendar) else { return nil }
        let lastText = (lastDay.flatMap { isDay($0) ? $0 : nil }) ?? firstDay
        let last = date(fromDay: lastText, calendar: calendar) ?? first
        let nowYear = calendar.component(.year, from: now)
        let firstYear = calendar.component(.year, from: first)
        let lastYear = calendar.component(.year, from: last)

        func label(_ date: Date, withYear: Bool) -> String {
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.setLocalizedDateFormatFromTemplate(withYear ? "MMMdyyyy" : "MMMd")
            return formatter.string(from: date)
        }

        let lastIsToday = calendar.isDate(last, inSameDayAs: now) || last > now
        let from = label(first, withYear: firstYear != nowYear)
        if lastText == firstDay { return lastIsToday ? "today" : from }
        let to = lastIsToday ? "today" : label(last, withYear: lastYear != nowYear)
        return from == to ? from : "\(from) – \(to)"
    }

    /// "Nov 30" for a `yyyy-MM-dd` day.
    static func shortDay(_ day: String, calendar: Calendar = .current, locale: Locale = .current) -> String? {
        guard isDay(day), let date = date(fromDay: day, calendar: calendar) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate("MMMd")
        return formatter.string(from: date)
    }

    private static func date(fromDay day: String, calendar: Calendar) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var components = DateComponents()
        components.year = parts[0]
        components.month = parts[1]
        components.day = parts[2]
        components.hour = 12
        return calendar.date(from: components)
    }
}
