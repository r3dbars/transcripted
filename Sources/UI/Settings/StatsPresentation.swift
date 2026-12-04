import Foundation

// Foundation-pure numbers and copy for the Stats page: one summary per
// stream (your dictation, your meetings), a one-year heatmap, streaks and
// personal records. Built once per snapshot off the main thread from the
// same local facts `TodayViewModel` already reads. Nothing here leaves the
// Mac, and nothing here goes into analytics.

/// The two streams Stats keeps apart: your own dictation, and meetings.
enum StatsStream: String, CaseIterable, Identifiable, Sendable {
    case dictation
    case meetings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dictation: return "Dictation"
        case .meetings: return "Meetings"
        }
    }
}

/// One day square in the heatmap.
struct StatsHeatmapCell: Equatable, Identifiable, Sendable {
    let day: Date
    /// Words dictated, or seconds of meetings, that day.
    let value: Int
    /// Dictations or meetings saved that day.
    let count: Int
    /// 0 (nothing) to 4 (busiest quarter of active days).
    let level: Int
    let isToday: Bool

    var id: TimeInterval { day.timeIntervalSinceReferenceDate }
}

struct StatsHeatmapMonthLabel: Equatable, Sendable {
    let column: Int
    let title: String
}

/// A GitHub-style year: `weekCount` columns of seven days, oldest first,
/// rows in the calendar's weekday order. Days after today are nil.
struct StatsHeatmap: Equatable, Sendable {
    static let weekCount = 53
    static let levelCount = 5

    let columns: [[StatsHeatmapCell?]]
    let monthLabels: [StatsHeatmapMonthLabel]
    /// Seven row labels; only every other row has text ("Mon", "Wed", "Fri").
    let weekdayLabels: [String]
    let activeDays: Int

    static let empty = StatsHeatmap(columns: [], monthLabels: [], weekdayLabels: [], activeDays: 0)

    func cell(column: Int, row: Int) -> StatsHeatmapCell? {
        guard columns.indices.contains(column), columns[column].indices.contains(row) else { return nil }
        return columns[column][row]
    }
}

struct StatsRecord: Equatable, Identifiable, Sendable {
    let title: String
    let value: String
    /// When it happened ("Oct 29", "Oct 2025").
    let detail: String

    var id: String { title }
}

/// One small figure under the headline ("This week · 7,318 words").
struct StatsFigure: Equatable, Identifiable, Sendable {
    let label: String
    let value: String
    let unit: String

    var id: String { label }
}

/// The line under the headline, with one emphasized span.
struct StatsSubline: Equatable, Sendable {
    let lead: String
    let emphasis: String
    let trail: String

    var plainText: String { lead + emphasis + trail }
}

struct StatsStreak: Equatable, Sendable {
    /// Days in a row ending today, or ending yesterday when today has nothing
    /// yet (so a streak doesn't look broken in the morning).
    let currentDays: Int
    let longestDays: Int
    /// Last day of the longest run (the most recent one on a tie).
    let longestEndedOn: Date?

    static let empty = StatsStreak(currentDays: 0, longestDays: 0, longestEndedOn: nil)
}

/// Everything one stream shows.
struct StatsStreamSummary: Equatable, Sendable {
    let stream: StatsStream
    /// All-time words dictated, or all-time meetings.
    let headline: Int
    let headlineUnit: String
    let subline: StatsSubline
    let figures: [StatsFigure]
    let streak: StatsStreak
    let heatmap: StatsHeatmap
    let records: [StatsRecord]

    static func empty(_ stream: StatsStream) -> StatsStreamSummary {
        StatsStreamSummary(
            stream: stream, headline: 0, headlineUnit: "", subline: StatsSubline(lead: "", emphasis: "", trail: ""),
            figures: [], streak: .empty, heatmap: .empty, records: []
        )
    }
}

struct StatsOverview: Equatable, Sendable {
    let dictation: StatsStreamSummary
    let meetings: StatsStreamSummary

    static let empty = StatsOverview(dictation: .empty(.dictation), meetings: .empty(.meetings))

    var hasAnyCapture: Bool { dictation.heatmapOrHeadlineHasData || meetings.heatmapOrHeadlineHasData }

    func summary(for stream: StatsStream) -> StatsStreamSummary {
        switch stream {
        case .dictation: return dictation
        case .meetings: return meetings
        }
    }
}

private extension StatsStreamSummary {
    var heatmapOrHeadlineHasData: Bool { headline > 0 || streak.longestDays > 0 }
}

// MARK: - Time saved

enum StatsTimeSaved {
    /// A typical typing speed, and a relaxed speaking pace.
    static let typingWordsPerMinute = 40.0
    static let speakingWordsPerMinute = 150.0

    /// Minutes saved by saying `words` instead of typing them.
    static func minutesSaved(words: Int) -> Double {
        let words = Double(max(0, words))
        return words / typingWordsPerMinute - words / speakingWordsPerMinute
    }

    /// "12 minutes", "1h 12m", "157 hours".
    static func copy(minutes: Double) -> String {
        let rounded = Int(minutes.rounded())
        if rounded < 1 { return "under a minute" }
        if rounded < 60 { return rounded == 1 ? "1 minute" : "\(rounded) minutes" }
        if rounded < 600 { return TodayCopy.duration(minutes: rounded) }
        return "\(TodayFormatterCache.decimalString(Int((minutes / 60).rounded()))) hours"
    }
}

// MARK: - Builder

enum StatsBuilder {
    private struct DayTotals {
        var value = 0
        var count = 0
    }

    static func build(
        meetings: [TodayMeetingFact],
        dictationDays: [TodayDictationDayFact],
        now: Date,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> StatsOverview {
        let today = calendar.startOfDay(for: now)

        var dictationByDay: [Date: DayTotals] = [:]
        for fact in dictationDays where fact.entries > 0 {
            let day = calendar.startOfDay(for: fact.day)
            guard day <= today else { continue }
            dictationByDay[day, default: DayTotals()].value += max(0, fact.words)
            dictationByDay[day, default: DayTotals()].count += fact.entries
        }

        var meetingsByDay: [Date: DayTotals] = [:]
        var longestMeeting: (seconds: Int, date: Date)?
        var meetingsWithDuration = 0
        var meetingSeconds = 0
        for meeting in meetings {
            let day = calendar.startOfDay(for: meeting.date)
            guard day <= today else { continue }
            let seconds = max(0, meeting.durationSeconds ?? 0)
            meetingsByDay[day, default: DayTotals()].value += seconds
            meetingsByDay[day, default: DayTotals()].count += 1
            if seconds > 0 {
                meetingsWithDuration += 1
                meetingSeconds += seconds
                if seconds >= (longestMeeting?.seconds ?? 1) {
                    longestMeeting = (seconds, meeting.date)
                }
            }
        }

        let context = Context(today: today, calendar: calendar, locale: locale)
        return StatsOverview(
            dictation: dictationSummary(byDay: dictationByDay, context: context),
            meetings: meetingsSummary(
                byDay: meetingsByDay,
                recordedSeconds: meetingSeconds,
                meetingsWithDuration: meetingsWithDuration,
                longestMeeting: longestMeeting,
                context: context
            )
        )
    }

    private struct Context {
        let today: Date
        let calendar: Calendar
        let locale: Locale

        var weekStart: Date { calendar.dateInterval(of: .weekOfYear, for: today)?.start ?? today }
        var monthStart: Date { calendar.dateInterval(of: .month, for: today)?.start ?? today }
    }

    private static func dictationSummary(byDay: [Date: DayTotals], context: Context) -> StatsStreamSummary {
        let totalWords = byDay.values.reduce(0) { $0 + $1.value }
        let streak = streak(activeDays: Set(byDay.keys), today: context.today, calendar: context.calendar)
        let subline: StatsSubline
        if totalWords > 0 {
            subline = StatsSubline(
                lead: "About ",
                emphasis: StatsTimeSaved.copy(minutes: StatsTimeSaved.minutesSaved(words: totalWords)),
                trail: " saved versus typing at \(Int(StatsTimeSaved.typingWordsPerMinute)) wpm"
            )
        } else {
            subline = StatsSubline(lead: "Hold your dictation key and talk. Your words add up here.", emphasis: "", trail: "")
        }
        let wordsUnit: (Int) -> String = { $0 == 1 ? "word" : "words" }
        let todayWords = byDay[context.today]?.value ?? 0
        let weekWords = sum(byDay, from: context.weekStart, to: context.today)
        let monthWords = sum(byDay, from: context.monthStart, to: context.today)

        var records: [StatsRecord] = []
        if let best = byDay.filter({ $0.value.value > 0 }).max(by: { ($0.value.value, $0.key) < ($1.value.value, $1.key) }) {
            records.append(StatsRecord(
                title: "Most words in a day",
                value: TodayCopy.words(best.value.value),
                detail: recordDate(best.key, context: context)
            ))
        }
        if let record = streakRecord(streak, context: context) { records.append(record) }
        if let week = bestBucket(byDay, component: .weekOfYear, context: context) {
            records.append(StatsRecord(
                title: "Best week",
                value: TodayCopy.words(week.value),
                detail: recordDate(week.start, context: context)
            ))
        }
        if let month = bestBucket(byDay, component: .month, context: context) {
            records.append(StatsRecord(
                title: "Best month",
                value: TodayCopy.words(month.value),
                detail: monthTitle(month.start, context: context)
            ))
        }

        return StatsStreamSummary(
            stream: .dictation,
            headline: totalWords,
            headlineUnit: totalWords == 1 ? "word dictated" : "words dictated",
            subline: subline,
            figures: [
                StatsFigure(label: "Today", value: TodayFormatterCache.decimalString(todayWords), unit: wordsUnit(todayWords)),
                StatsFigure(label: "This week", value: TodayFormatterCache.decimalString(weekWords), unit: wordsUnit(weekWords)),
                StatsFigure(label: "This month", value: TodayFormatterCache.decimalString(monthWords), unit: wordsUnit(monthWords)),
                streakFigure(streak),
            ],
            streak: streak,
            heatmap: heatmap(byDay: byDay, context: context),
            records: records
        )
    }

    private static func meetingsSummary(
        byDay: [Date: DayTotals],
        recordedSeconds: Int,
        meetingsWithDuration: Int,
        longestMeeting: (seconds: Int, date: Date)?,
        context: Context
    ) -> StatsStreamSummary {
        let total = byDay.values.reduce(0) { $0 + $1.count }
        let streak = streak(activeDays: Set(byDay.keys), today: context.today, calendar: context.calendar)
        let subline: StatsSubline
        if recordedSeconds > 0, meetingsWithDuration > 0 {
            let average = Double(recordedSeconds) / Double(meetingsWithDuration)
            subline = StatsSubline(
                lead: "",
                emphasis: hoursCopy(seconds: recordedSeconds),
                trail: " recorded \u{00B7} \(TodayCopy.duration(seconds: average)) on average"
            )
        } else if total > 0 {
            subline = StatsSubline(lead: "No recorded lengths yet", emphasis: "", trail: "")
        } else {
            subline = StatsSubline(lead: "Record a call and it shows up here.", emphasis: "", trail: "")
        }
        let todayCount = byDay[context.today]?.count ?? 0
        let weekSeconds = sum(byDay, from: context.weekStart, to: context.today)
        let monthSeconds = sum(byDay, from: context.monthStart, to: context.today)

        var records: [StatsRecord] = []
        if let longestMeeting {
            records.append(StatsRecord(
                title: "Longest meeting",
                value: TodayCopy.duration(seconds: TimeInterval(longestMeeting.seconds)),
                detail: recordDate(context.calendar.startOfDay(for: longestMeeting.date), context: context)
            ))
        }
        if let busiest = byDay.filter({ $0.value.count > 0 }).max(by: { ($0.value.count, $0.key) < ($1.value.count, $1.key) }),
           busiest.value.count > 1 {
            records.append(StatsRecord(
                title: "Most in a day",
                value: TodayCopy.count(busiest.value.count, singular: "meeting", plural: "meetings"),
                detail: recordDate(busiest.key, context: context)
            ))
        }
        if let week = bestBucket(byDay, component: .weekOfYear, context: context) {
            records.append(StatsRecord(
                title: "Busiest week",
                value: TodayCopy.duration(seconds: TimeInterval(week.value)),
                detail: recordDate(week.start, context: context)
            ))
        }
        if let record = streakRecord(streak, context: context) { records.append(record) }

        return StatsStreamSummary(
            stream: .meetings,
            headline: total,
            headlineUnit: total == 1 ? "meeting" : "meetings",
            subline: subline,
            figures: [
                StatsFigure(
                    label: "Today",
                    value: TodayFormatterCache.decimalString(todayCount),
                    unit: todayCount == 1 ? "meeting" : "meetings"
                ),
                StatsFigure(label: "This week", value: TodayCopy.duration(seconds: TimeInterval(weekSeconds)), unit: ""),
                StatsFigure(label: "This month", value: TodayCopy.duration(seconds: TimeInterval(monthSeconds)), unit: ""),
                streakFigure(streak),
            ],
            streak: streak,
            heatmap: heatmap(byDay: byDay, context: context),
            records: records
        )
    }

    // MARK: Streaks

    static func streak(activeDays: Set<Date>, today: Date, calendar: Calendar) -> StatsStreak {
        let today = calendar.startOfDay(for: today)
        let days = activeDays.map { calendar.startOfDay(for: $0) }.filter { $0 <= today }
        guard !days.isEmpty else { return .empty }
        let active = Set(days)

        var currentDays = 0
        let yesterday = TodayClockPolicy.startOfDay(addingDays: -1, to: today, calendar: calendar)
        if var cursor = active.contains(today) ? today : yesterday.flatMap({ active.contains($0) ? $0 : nil }) {
            while active.contains(cursor) {
                currentDays += 1
                guard let previous = TodayClockPolicy.startOfDay(addingDays: -1, to: cursor, calendar: calendar) else { break }
                cursor = previous
            }
        }

        var longest = 0
        var longestEnd: Date?
        var run = 0
        var previousDay: Date?
        for day in active.sorted() {
            if let previousDay, TodayClockPolicy.startOfDay(addingDays: 1, to: previousDay, calendar: calendar) == day {
                run += 1
            } else {
                run = 1
            }
            if run >= longest {
                longest = run
                longestEnd = day
            }
            previousDay = day
        }
        return StatsStreak(currentDays: currentDays, longestDays: longest, longestEndedOn: longestEnd)
    }

    private static func streakFigure(_ streak: StatsStreak) -> StatsFigure {
        StatsFigure(
            label: "Streak",
            value: TodayFormatterCache.decimalString(streak.currentDays),
            unit: "\(streak.currentDays == 1 ? "day" : "days") \u{00B7} best \(TodayFormatterCache.decimalString(streak.longestDays))"
        )
    }

    private static func streakRecord(_ streak: StatsStreak, context: Context) -> StatsRecord? {
        guard streak.longestDays > 1, let end = streak.longestEndedOn else { return nil }
        return StatsRecord(
            title: "Longest streak",
            value: TodayCopy.count(streak.longestDays, singular: "day", plural: "days"),
            detail: recordDate(end, context: context)
        )
    }

    // MARK: Heatmap

    /// Quartile shading over the active days in view, like GitHub's: level 1
    /// is the quietest quarter, 4 the busiest, and the single busiest day is
    /// always 4.
    static func levels(for values: [Int]) -> (Int) -> Int {
        let active = values.filter { $0 > 0 }.sorted()
        guard let maxValue = active.last else { return { _ in 0 } }
        func quantile(_ p: Double) -> Int { active[Int(Double(active.count - 1) * p)] }
        let q1 = quantile(0.25), q2 = quantile(0.5), q3 = quantile(0.75)
        return { value in
            if value <= 0 { return 0 }
            if value >= maxValue { return 4 }
            if value <= q1 { return 1 }
            if value <= q2 { return 2 }
            if value <= q3 { return 3 }
            return 4
        }
    }

    private static func heatmap(byDay: [Date: DayTotals], context: Context) -> StatsHeatmap {
        let calendar = context.calendar
        let dayCount = StatsHeatmap.weekCount * 7
        guard let start = TodayClockPolicy.startOfDay(
            addingDays: -(StatsHeatmap.weekCount - 1) * 7,
            to: context.weekStart,
            calendar: calendar
        ) else { return .empty }

        var days: [Date] = []
        days.reserveCapacity(dayCount)
        for offset in 0..<dayCount {
            guard let day = TodayClockPolicy.startOfDay(addingDays: offset, to: start, calendar: calendar) else { break }
            days.append(day)
        }
        // A day with a meeting but no saved length still shades as active.
        func shadingValue(_ totals: DayTotals) -> Int { totals.count > 0 ? max(1, totals.value) : 0 }
        let level = levels(for: days.filter { $0 <= context.today }.map { shadingValue(byDay[$0] ?? DayTotals()) })

        var columns: [[StatsHeatmapCell?]] = Array(repeating: Array(repeating: nil, count: 7), count: StatsHeatmap.weekCount)
        var activeDays = 0
        for (index, day) in days.enumerated() where day <= context.today {
            let totals = byDay[day] ?? DayTotals()
            if totals.count > 0 { activeDays += 1 }
            columns[index / 7][index % 7] = StatsHeatmapCell(
                day: day,
                value: totals.value,
                count: totals.count,
                level: level(shadingValue(totals)),
                isToday: day == context.today
            )
        }

        var monthLabels: [StatsHeatmapMonthLabel] = []
        for column in 0..<StatsHeatmap.weekCount {
            let columnDays = days[(column * 7)..<min(days.count, column * 7 + 7)]
            guard let first = columnDays.first(where: { calendar.component(.day, from: $0) == 1 }) else { continue }
            // Leave room for the label before the next one and the edge.
            if let last = monthLabels.last, column - last.column < 3 { continue }
            guard column <= StatsHeatmap.weekCount - 3 else { continue }
            monthLabels.append(StatsHeatmapMonthLabel(
                column: column,
                title: TodayFormatterCache.string(from: first, template: "MMM", locale: context.locale, calendar: calendar)
            ))
        }

        let weekdayLabels: [String] = days.prefix(7).enumerated().map { row, day in
            row % 2 == 1 ? TodayCopy.weekdayShort(for: day, locale: context.locale, calendar: calendar) : ""
        }

        return StatsHeatmap(columns: columns, monthLabels: monthLabels, weekdayLabels: weekdayLabels, activeDays: activeDays)
    }

    // MARK: Helpers

    private static func sum(_ byDay: [Date: DayTotals], from start: Date, to end: Date) -> Int {
        byDay.reduce(0) { $1.key >= start && $1.key <= end ? $0 + $1.value.value : $0 }
    }

    private static func bestBucket(
        _ byDay: [Date: DayTotals],
        component: Calendar.Component,
        context: Context
    ) -> (start: Date, value: Int)? {
        var buckets: [Date: Int] = [:]
        for (day, totals) in byDay where totals.value > 0 {
            guard let start = context.calendar.dateInterval(of: component, for: day)?.start else { continue }
            buckets[start, default: 0] += totals.value
        }
        return buckets.max { ($0.value, $0.key) < ($1.value, $1.key) }.map { (start: $0.key, value: $0.value) }
    }

    private static func recordDate(_ day: Date, context: Context) -> String {
        let sameYear = context.calendar.component(.year, from: day) == context.calendar.component(.year, from: context.today)
        return TodayFormatterCache.string(
            from: day,
            template: sameYear ? "MMMd" : "MMMyyyy",
            locale: context.locale,
            calendar: context.calendar
        )
    }

    private static func monthTitle(_ month: Date, context: Context) -> String {
        let sameYear = context.calendar.component(.year, from: month) == context.calendar.component(.year, from: context.today)
        return TodayFormatterCache.string(
            from: month,
            template: sameYear ? "MMM" : "MMMyyyy",
            locale: context.locale,
            calendar: context.calendar
        )
    }

    /// "449h" for long totals, "1h 12m" below ten hours.
    static func hoursCopy(seconds: Int) -> String {
        guard seconds >= 36_000 else { return TodayCopy.duration(seconds: TimeInterval(seconds)) }
        return "\(TodayFormatterCache.decimalString(Int((Double(seconds) / 3_600).rounded())))h"
    }
}

// MARK: - Copy

enum StatsCopy {
    /// "Thu, Mar 14 · 6,412 words", "Tue, Sep 9 · 2 meetings · 1h 5m".
    static func tooltip(
        _ cell: StatsHeatmapCell,
        stream: StatsStream,
        locale: Locale = .current,
        calendar: Calendar = .current
    ) -> String {
        let date = TodayFormatterCache.string(from: cell.day, template: "EEEMMMd", locale: locale, calendar: calendar)
        let detail: String
        switch stream {
        case .dictation:
            detail = cell.count > 0 ? TodayCopy.words(cell.value) : "No dictation"
        case .meetings:
            if cell.count == 0 {
                detail = "No meetings"
            } else {
                let count = TodayCopy.count(cell.count, singular: "meeting", plural: "meetings")
                detail = cell.value > 0 ? "\(count) \u{00B7} \(TodayCopy.duration(seconds: TimeInterval(cell.value)))" : count
            }
        }
        return "\(date) \u{00B7} \(detail)"
    }

    static func activeDays(_ count: Int) -> String {
        TodayCopy.count(count, singular: "active day", plural: "active days")
    }
}
