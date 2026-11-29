import Foundation

// MARK: - Clock and time zone for one tool call
//
// Every JSON reply states times the same way: ISO 8601 in the user's local
// zone with a numeric offset, e.g. `2026-11-27T18:23:11-06:00`. The stored
// captures use two conventions, so this file is the one place that converts:
//
// - Meetings store a local wall-clock time with no zone (`2026-11-27T10:02:19`).
//   That time keeps its digits and gets the offset the user's current zone
//   uses at that wall-clock time. In the repeated fall-back hour the earlier
//   (daylight) offset wins; a time inside the spring-forward gap keeps its
//   digits with the offset in effect before the jump, which names the same
//   instant the clock would have shown.
// - Dictation and writing store an instant with a zone (`...Z`, `+0000`,
//   `-05:00`). That instant is shown in the user's zone.
//
// Raw Markdown replies are never rewritten. Tests inject `now` and the zone so
// nothing here reads the real clock.

struct MCPTimeContext {
    let now: Date
    let timeZone: TimeZone

    init(now: Date, timeZone: TimeZone) {
        self.now = now
        self.timeZone = timeZone
    }

    /// The real clock and the Mac's current zone. Resets Foundation's cached
    /// system zone first so a long-running server follows a zone change.
    static func live() -> MCPTimeContext {
        NSTimeZone.resetSystemTimeZone()
        return MCPTimeContext(now: Date(), timeZone: TimeZone.current)
    }

    /// Gregorian, weeks start on Monday, in the user's zone.
    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.locale = Locale(identifier: "en_US_POSIX")
        calendar.firstWeekday = 2
        calendar.minimumDaysInFirstWeek = 4
        return calendar
    }

    /// Today's local calendar day, `YYYY-MM-DD`.
    var today: String { CaptureTime.dayString(for: now, in: timeZone) }

    /// `now` as local ISO 8601 with an offset.
    var nowString: String { CaptureTime.localString(for: now, in: timeZone) }

    /// A stored capture timestamp as local ISO 8601 with an offset. Values
    /// that do not look like a date-time (or are already a bare day) come back
    /// unchanged.
    func localTimestamp(_ stored: String) -> String {
        CaptureTime.localTimestamp(stored, in: timeZone)
    }

    /// A day file's `datetime` as local time with an offset. A day with no
    /// entries stores a placeholder time (midnight UTC), which would land on
    /// the day before its own `date` west of UTC; it shows the local start of
    /// `date` instead, so the two always agree.
    func dayTimestamp(stored: String, date: String, entryCount: Int) -> String {
        guard entryCount == 0 else { return localTimestamp(stored) }
        return CaptureTime.localTimestamp(date + "T00:00:00", in: timeZone)
    }

    /// Rewrites one string field of every element to local time with an offset.
    /// The `search` reply uses this for its `datetime` fields.
    func localizeTimestamps<T>(in items: inout [T], at keyPath: WritableKeyPath<T, String>) {
        for index in items.indices {
            items[index][keyPath: keyPath] = localTimestamp(items[index][keyPath: keyPath])
        }
    }
}

enum CaptureTime {
    struct Parsed {
        /// The digits as written, read as if they were UTC.
        let wallClockAsUTC: Date
        /// Offset written in the value, in seconds east of UTC; nil when the
        /// value has no zone (a meeting's local wall-clock time).
        let writtenOffset: Int?
    }

    private static let pattern = try! NSRegularExpression(
        pattern: #"^(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2})(?::(\d{2})(?:[.,]\d+)?)?\s*(Z|z|[+-]\d{2}(?::?\d{2})?)?$"#
    )

    private static var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }

    static func parse(_ value: String) -> Parsed? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        guard let match = pattern.firstMatch(in: trimmed, range: range) else { return nil }
        func group(_ index: Int) -> String? {
            guard let r = Range(match.range(at: index), in: trimmed) else { return nil }
            return String(trimmed[r])
        }
        guard let year = group(1).flatMap(Int.init),
              let month = group(2).flatMap(Int.init),
              let day = group(3).flatMap(Int.init),
              let hour = group(4).flatMap(Int.init),
              let minute = group(5).flatMap(Int.init) else { return nil }
        let second = group(6).flatMap(Int.init) ?? 0
        guard (1...12).contains(month), (1...31).contains(day), (0...23).contains(hour),
              (0...59).contains(minute), (0...60).contains(second) else { return nil }

        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = min(second, 59)
        let calendar = utcCalendar
        guard let wall = calendar.date(from: components),
              calendar.component(.day, from: wall) == day else { return nil }

        var offset: Int?
        if let zone = group(7) {
            if zone == "Z" || zone == "z" {
                offset = 0
            } else {
                let sign = zone.hasPrefix("-") ? -1 : 1
                let digits = zone.dropFirst().filter(\.isNumber)
                let hours = Int(digits.prefix(2)) ?? 0
                let minutes = digits.count > 2 ? Int(digits.suffix(2)) ?? 0 : 0
                offset = sign * (hours * 3600 + minutes * 60)
            }
        }
        return Parsed(wallClockAsUTC: wall, writtenOffset: offset)
    }

    static func localTimestamp(_ stored: String, in timeZone: TimeZone) -> String {
        guard let parsed = parse(stored) else { return stored }
        if let written = parsed.writtenOffset {
            let instant = parsed.wallClockAsUTC.addingTimeInterval(TimeInterval(-written))
            return localString(for: instant, in: timeZone)
        }
        let offset = offsetForWallClock(parsed.wallClockAsUTC, in: timeZone)
        return format(wallClockAsUTC: parsed.wallClockAsUTC, offset: offset)
    }

    /// The offset `timeZone` uses at a wall-clock time (given as its digits
    /// read as UTC). Overlap: the larger (earlier, daylight) offset. Gap: the
    /// offset in effect before the transition.
    static func offsetForWallClock(_ wallClockAsUTC: Date, in timeZone: TimeZone) -> Int {
        let before = timeZone.secondsFromGMT(for: wallClockAsUTC.addingTimeInterval(-14 * 3600))
        let after = timeZone.secondsFromGMT(for: wallClockAsUTC.addingTimeInterval(14 * 3600))
        let valid = Set([before, after]).filter { candidate in
            timeZone.secondsFromGMT(for: wallClockAsUTC.addingTimeInterval(TimeInterval(-candidate))) == candidate
        }
        if let best = valid.max() { return best }
        return before
    }

    static func localString(for instant: Date, in timeZone: TimeZone) -> String {
        let offset = timeZone.secondsFromGMT(for: instant)
        return format(wallClockAsUTC: instant.addingTimeInterval(TimeInterval(offset)), offset: offset)
    }

    static func dayString(for instant: Date, in timeZone: TimeZone) -> String {
        String(localString(for: instant, in: timeZone).prefix(10))
    }

    private static func format(wallClockAsUTC: Date, offset: Int) -> String {
        let c = utcCalendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: wallClockAsUTC)
        let sign = offset < 0 ? "-" : "+"
        let magnitude = abs(offset)
        let clock = String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d",
            c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0
        )
        return clock + sign + String(format: "%02d:%02d", magnitude / 3600, (magnitude % 3600) / 60)
    }
}
