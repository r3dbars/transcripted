import Foundation

// MARK: - Date arguments
//
// `date`, `date_from` and `date_to` accept a calendar day or a few plain
// expressions. Each expression resolves to a start day and an end day in the
// user's zone: `date_from` takes the start, `date_to` the end, `date` the whole
// range. Anything else is an input error that says what is accepted. The
// resolver takes the clock and zone from `MCPTimeContext`, never the system.

/// One local calendar day range, both ends inclusive, as `YYYY-MM-DD`.
struct DayRange: Equatable {
    let start: String
    let end: String
}

/// Resolved `date` / `date_from` / `date_to` for one call.
struct DateFilter: Equatable {
    let from: String?
    let to: String?

    static let none = DateFilter(from: nil, to: nil)

    /// What the reply echoes, or nil when no date argument was given.
    var echo: ResolvedDateRange? {
        from == nil && to == nil ? nil : ResolvedDateRange(from: from, to: to)
    }
}

enum DateExpression {
    static let acceptedForms = "YYYY-MM-DD, an ISO 8601 date-time (its local day is used; midnight means the day as written), today, yesterday, a weekday name such as Monday (the most recent one, today included), N days ago, last N days, this week, last week (weeks run Monday to Sunday), this month, last month"

    private static let isoDay = try! NSRegularExpression(pattern: #"^(\d{4})-(\d{2})-(\d{2})$"#)
    /// A date-time whose clock part is exactly midnight, in any zone or none.
    private static let midnight = try! NSRegularExpression(
        pattern: #"^\d{4}-\d{2}-\d{2}[Tt ]00:00(?::00(?:[.,]0+)?)?\s*(?:Z|z|[+-]\d{2}(?::?\d{2})?)?$"#
    )
    /// Weekday names and their three-letter forms; Sunday = 1, as `Calendar` counts.
    private static let weekdays: [String: Int] = [
        "sunday": 1, "sun": 1, "monday": 2, "mon": 2, "tuesday": 3, "tue": 3,
        "wednesday": 4, "wed": 4, "thursday": 5, "thu": 5, "friday": 6, "fri": 6,
        "saturday": 7, "sat": 7,
    ]
    private static let daysAgo = try! NSRegularExpression(pattern: #"^(\d{1,5}) days? ago$"#)
    private static let lastDays = try! NSRegularExpression(pattern: #"^(?:last|past|previous) (\d{1,5}) days?$"#)

    /// Resolves one argument value, or nil when it is not an accepted form.
    static func resolve(_ raw: String, time: MCPTimeContext) -> DayRange? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let calendar = time.calendar

        if let day = calendarDay(trimmed, calendar: calendar) {
            return DayRange(start: day, end: day)
        }
        if let parsed = CaptureTime.parse(trimmed) {
            // Clients often send a plain date as midnight UTC. Midnight in any
            // zone means the day as written, not the local day of that
            // instant (which is the day before for anyone west of UTC).
            let day: String
            if isMidnight(trimmed) {
                day = String(trimmed.prefix(10))
            } else if let written = parsed.writtenOffset {
                let instant = parsed.wallClockAsUTC.addingTimeInterval(TimeInterval(-written))
                day = CaptureTime.dayString(for: instant, in: time.timeZone)
            } else {
                day = String(trimmed.prefix(10))
            }
            return DayRange(start: day, end: day)
        }

        let phrase = trimmed.lowercased()
            .replacingOccurrences(of: "_", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let today = calendar.startOfDay(for: time.now)

        func shifted(_ days: Int, from base: Date = today) -> Date {
            calendar.date(byAdding: .day, value: days, to: base) ?? base
        }
        func range(_ start: Date, _ end: Date) -> DayRange {
            DayRange(start: dayString(start, calendar: calendar), end: dayString(end, calendar: calendar))
        }

        switch phrase {
        case "today":
            return range(today, today)
        case "yesterday":
            let day = shifted(-1)
            return range(day, day)
        case "this week", "last week":
            let weekday = calendar.component(.weekday, from: today) // Sunday = 1
            let monday = shifted(-((weekday + 5) % 7))
            let start = phrase == "this week" ? monday : shifted(-7, from: monday)
            return range(start, shifted(6, from: start))
        case "this month", "last month":
            let components = calendar.dateComponents([.year, .month], from: today)
            guard let thisMonth = calendar.date(from: components) else { return nil }
            let start = phrase == "this month"
                ? thisMonth
                : (calendar.date(byAdding: .month, value: -1, to: thisMonth) ?? thisMonth)
            let nextMonth = calendar.date(byAdding: .month, value: 1, to: start) ?? start
            return range(start, shifted(-1, from: nextMonth))
        default:
            break
        }

        if let weekday = weekdays[phrase.hasSuffix(".") ? String(phrase.dropLast()) : phrase] {
            let back = (calendar.component(.weekday, from: today) - weekday + 7) % 7
            let day = shifted(-back)
            return range(day, day)
        }
        if let n = firstNumber(daysAgo, in: phrase) {
            let day = shifted(-n)
            return range(day, day)
        }
        if let n = firstNumber(lastDays, in: phrase), n >= 1 {
            return range(shifted(-(n - 1)), today)
        }
        return nil
    }

    /// A real `YYYY-MM-DD` day (rejects 2026-13-45 and 2026-02-30).
    private static func calendarDay(_ value: String, calendar: Calendar) -> String? {
        let range = NSRange(value.startIndex..., in: value)
        guard let match = isoDay.firstMatch(in: value, range: range),
              let year = Range(match.range(at: 1), in: value).flatMap({ Int(value[$0]) }),
              let month = Range(match.range(at: 2), in: value).flatMap({ Int(value[$0]) }),
              let day = Range(match.range(at: 3), in: value).flatMap({ Int(value[$0]) }),
              (1...12).contains(month), (1...31).contains(day) else { return nil }
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = 12
        guard let date = calendar.date(from: components),
              calendar.component(.month, from: date) == month,
              calendar.component(.day, from: date) == day else { return nil }
        return value
    }

    private static func isMidnight(_ value: String) -> Bool {
        midnight.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
    }

    private static func firstNumber(_ regex: NSRegularExpression, in phrase: String) -> Int? {
        let range = NSRange(phrase.startIndex..., in: phrase)
        guard let match = regex.firstMatch(in: phrase, range: range),
              let r = Range(match.range(at: 1), in: phrase) else { return nil }
        return Int(phrase[r])
    }

    private static func dayString(_ date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}

extension ToolArguments {
    /// Reads `date` (when the tool has it), `date_from` and `date_to`.
    func dateFilter(time: MCPTimeContext) throws -> DateFilter {
        let date = try resolvedDay("date", time: time)
        let from = try resolvedDay("date_from", time: time)
        let to = try resolvedDay("date_to", time: time)

        if let date {
            if from != nil || to != nil {
                throw ToolInputError(
                    "Pass either date, or date_from and/or date_to, not both. date covers a whole day or range on its own: send only date (for example {\"date\":\"last week\"}), or drop date and keep date_from and/or date_to."
                )
            }
            return DateFilter(from: date.start, to: date.end)
        }

        let filter = DateFilter(from: from?.start, to: to?.end)
        if let start = filter.from, let end = filter.to, start > end {
            throw ToolInputError(
                "date_from (\(start)) is after date_to (\(end)), so nothing can match. Swap them, or pass only one of them."
            )
        }
        return filter
    }

    private func resolvedDay(_ key: String, time: MCPTimeContext) throws -> DayRange? {
        guard let raw = try string(key) else { return nil }
        guard let range = DateExpression.resolve(raw, time: time) else {
            throw ToolInputError(
                "\(key): \"\(Self.shortened(raw))\" is not a date this server understands. Today is \(time.today) (\(time.timeZone.identifier)). Use \(DateExpression.acceptedForms)."
            )
        }
        return range
    }
}
