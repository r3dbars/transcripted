import CoreGraphics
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

/// Which stream the Stats page shows. A stream the person picks sticks.
/// Otherwise the first loaded library with anything saved sets the default
/// (a meetings-only library opens on Meetings instead of an empty Dictation
/// view), and that default holds while the page is open, so a first
/// dictation doesn't swap the page under the reader.
struct StatsStreamSelection: Equatable {
    var chosen: StatsStream?
    private(set) var settledDefault: StatsStream?

    static func automaticDefault(for overview: StatsOverview) -> StatsStream {
        overview.dictation.headline == 0 && overview.meetings.headline > 0 ? .meetings : .dictation
    }

    func stream(for overview: StatsOverview) -> StatsStream {
        chosen ?? settledDefault ?? Self.automaticDefault(for: overview)
    }

    /// Settles the default from the first loaded snapshot that has a capture.
    mutating func observe(_ overview: StatsOverview, hasLoaded: Bool) {
        guard settledDefault == nil, hasLoaded, overview.hasAnyCapture else { return }
        settledDefault = Self.automaticDefault(for: overview)
    }

    /// The page went away; the next visit settles its default again.
    mutating func pageDisappeared() {
        settledDefault = nil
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

/// All-time counts the Meetings and Dictations headers quote ("142 meetings
/// · 61 hours"). Built with the Stats snapshot, so reading them is free.
struct StatsLibraryTotals: Equatable, Sendable {
    let meetings: Int
    /// Summed length of the meetings that have a recorded length.
    let meetingSeconds: Int
    let dictations: Int

    static let empty = StatsLibraryTotals(meetings: 0, meetingSeconds: 0, dictations: 0)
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
    /// All-time counts for the Meetings and Dictations page headers.
    var totals: StatsLibraryTotals = .empty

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
        var dictationEntries = 0
        for fact in dictationDays where fact.entries > 0 {
            let day = calendar.startOfDay(for: fact.day)
            guard day <= today else { continue }
            dictationEntries += fact.entries
            dictationByDay[day, default: DayTotals()].value += max(0, fact.words)
            dictationByDay[day, default: DayTotals()].count += fact.entries
        }

        var meetingsByDay: [Date: DayTotals] = [:]
        var longestMeeting: (seconds: Int, day: Date)?
        var meetingsWithDuration = 0
        var meetingSeconds = 0
        var meetingsAheadOfToday = 0
        var meetingTotal = 0
        for meeting in meetings {
            // A meeting stamped later than now (clock skew, a bad import)
            // doesn't count yet, even when it falls on today's date.
            guard (meeting.recordedAt?.instant ?? meeting.date) <= now else { continue }
            meetingTotal += 1
            let day = meetingDay(meeting, calendar: calendar)
            let seconds = max(0, meeting.durationSeconds ?? 0)
            if seconds > 0 {
                meetingsWithDuration += 1
                meetingSeconds += seconds
            }
            // Recorded further east on a date still ahead of today here: it
            // counts in the all-time totals, and on its day once that arrives.
            guard day <= today else {
                meetingsAheadOfToday += 1
                continue
            }
            meetingsByDay[day, default: DayTotals()].value += seconds
            meetingsByDay[day, default: DayTotals()].count += 1
            if seconds > 0 {
                if seconds >= (longestMeeting?.seconds ?? 1) {
                    longestMeeting = (seconds, day)
                }
            }
        }

        let context = Context(today: today, calendar: calendar, locale: locale)
        return StatsOverview(
            dictation: dictationSummary(byDay: dictationByDay, context: context),
            meetings: meetingsSummary(
                byDay: meetingsByDay,
                meetingsAheadOfToday: meetingsAheadOfToday,
                recordedSeconds: meetingSeconds,
                meetingsWithDuration: meetingsWithDuration,
                longestMeeting: longestMeeting,
                context: context
            ),
            totals: StatsLibraryTotals(
                meetings: meetingTotal,
                meetingSeconds: meetingSeconds,
                dictations: dictationEntries
            )
        )
    }

    /// The day a meeting counts on: the calendar day it was recorded on
    /// where it was recorded (from the offset in `recorded_at`), so travel
    /// doesn't move it. Files without an offset use the current time zone.
    static func meetingDay(_ meeting: TodayMeetingFact, calendar: Calendar) -> Date {
        meeting.recordedAt?.day(in: calendar) ?? calendar.startOfDay(for: meeting.date)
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
            let minutes = StatsTimeSaved.minutesSaved(words: totalWords)
            let trail = " saved versus typing at \(Int(StatsTimeSaved.typingWordsPerMinute)) wpm"
            subline = minutes.rounded() < 1
                ? StatsSubline(lead: "", emphasis: "Under a minute", trail: trail)
                : StatsSubline(lead: "About ", emphasis: StatsTimeSaved.copy(minutes: minutes), trail: trail)
        } else {
            subline = StatsSubline(lead: "No dictation yet. Your words add up here.", emphasis: "", trail: "")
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
        meetingsAheadOfToday: Int,
        recordedSeconds: Int,
        meetingsWithDuration: Int,
        longestMeeting: (seconds: Int, day: Date)?,
        context: Context
    ) -> StatsStreamSummary {
        let total = byDay.values.reduce(meetingsAheadOfToday) { $0 + $1.count }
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
        let week = meetingFigure("This week", byDay, from: context.weekStart, to: context.today)
        let month = meetingFigure("This month", byDay, from: context.monthStart, to: context.today)

        var records: [StatsRecord] = []
        if let longestMeeting {
            records.append(StatsRecord(
                title: "Longest meeting",
                value: TodayCopy.duration(seconds: TimeInterval(longestMeeting.seconds)),
                detail: recordDate(longestMeeting.day, context: context)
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
                week,
                month,
                streakFigure(streak),
            ],
            streak: streak,
            heatmap: heatmap(byDay: byDay, context: context),
            records: records
        )
    }

    /// Time recorded in a period, or the meeting count when none of its
    /// meetings saved a length (so it never reads as "0m").
    private static func meetingFigure(
        _ label: String,
        _ byDay: [Date: DayTotals],
        from start: Date,
        to end: Date
    ) -> StatsFigure {
        let seconds = sum(byDay, from: start, to: end)
        if seconds > 0 {
            return StatsFigure(label: label, value: TodayCopy.duration(seconds: TimeInterval(seconds)), unit: "")
        }
        let count = byDay.reduce(0) { $1.key >= start && $1.key <= end ? $0 + $1.value.count : $0 }
        guard count > 0 else { return StatsFigure(label: label, value: "0m", unit: "") }
        return StatsFigure(
            label: label,
            value: TodayFormatterCache.decimalString(count),
            unit: count == 1 ? "meeting" : "meetings"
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
        // Step back 52 weeks, then snap to that week's start: counting days
        // across a skipped civil day would otherwise land mid-week.
        guard let shifted = TodayClockPolicy.startOfDay(
            addingDays: -(StatsHeatmap.weekCount - 1) * 7,
            to: context.weekStart,
            calendar: calendar
        ), let start = calendar.dateInterval(of: .weekOfYear, for: shifted)?.start else { return .empty }

        // Place each day by its own week and weekday rather than by counting
        // offsets, so a civil day a time zone skips leaves an empty slot
        // instead of shifting every later day onto the wrong row.
        var placed: [(day: Date, column: Int, row: Int)] = []
        placed.reserveCapacity(dayCount)
        var cursor = start
        while placed.count < dayCount {
            // Whole days between week starts, rounded to weeks: robust to an
            // hour lost or gained to DST and to a skipped day.
            guard let weekStart = calendar.dateInterval(of: .weekOfYear, for: cursor)?.start,
                  let dayGap = calendar.dateComponents([.day], from: start, to: weekStart).day else { break }
            let weeks = (dayGap + 3) / 7
            guard weeks < StatsHeatmap.weekCount else { break }
            let row = (calendar.component(.weekday, from: cursor) - calendar.firstWeekday + 7) % 7
            placed.append((cursor, max(0, weeks), row))
            guard let next = TodayClockPolicy.startOfDay(addingDays: 1, to: cursor, calendar: calendar),
                  next > cursor else { break }
            cursor = next
        }
        let days = placed.map(\.day)
        // A day with a meeting but no saved length still shades as active.
        func shadingValue(_ totals: DayTotals) -> Int { totals.count > 0 ? max(1, totals.value) : 0 }
        let level = levels(for: days.filter { $0 <= context.today }.map { shadingValue(byDay[$0] ?? DayTotals()) })

        var columns: [[StatsHeatmapCell?]] = Array(repeating: Array(repeating: nil, count: 7), count: StatsHeatmap.weekCount)
        var columnDays: [[Date]] = Array(repeating: [], count: StatsHeatmap.weekCount)
        var activeDays = 0
        for slot in placed {
            columnDays[slot.column].append(slot.day)
            guard slot.day <= context.today else { continue }
            let totals = byDay[slot.day] ?? DayTotals()
            if totals.count > 0 { activeDays += 1 }
            columns[slot.column][slot.row] = StatsHeatmapCell(
                day: slot.day,
                value: totals.value,
                count: totals.count,
                level: level(shadingValue(totals)),
                isToday: slot.day == context.today
            )
        }

        var monthLabels: [StatsHeatmapMonthLabel] = []
        for column in 0..<StatsHeatmap.weekCount {
            guard let first = columnDays[column].first(where: { calendar.component(.day, from: $0) == 1 }) else { continue }
            // Leave room for the label before the next one and the edge.
            if let last = monthLabels.last, column - last.column < 3 { continue }
            guard column <= StatsHeatmap.weekCount - 3 else { continue }
            monthLabels.append(StatsHeatmapMonthLabel(
                column: column,
                title: TodayFormatterCache.string(from: first, template: "MMM", locale: context.locale, calendar: calendar)
            ))
        }

        let weekdayLabels: [String] = (0..<7).map { row in
            guard row % 2 == 1, let day = placed.first(where: { $0.row == row })?.day else { return "" }
            return TodayCopy.weekdayShort(for: day, locale: context.locale, calendar: calendar)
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

// MARK: - Heatmap layout

struct StatsHeatmapCoordinate: Equatable {
    let column: Int
    let row: Int
}

/// Square positions for a given width: equal steps that end exactly at the
/// right edge, each edge rounded to the display's pixel grid.
struct StatsHeatmapLayout: Equatable {
    static let gap: CGFloat = 3

    let width: CGFloat
    let scale: CGFloat

    private var step: CGFloat {
        max(0, (width + Self.gap) / CGFloat(StatsHeatmap.weekCount))
    }

    var height: CGFloat {
        guard width > 0 else { return 0 }
        return snap(7 * step - Self.gap)
    }

    func rect(column: Int, row: Int) -> CGRect {
        let cell = max(1, step - Self.gap)
        let minX = snap(CGFloat(column) * step)
        let minY = snap(CGFloat(row) * step)
        let maxX = snap(CGFloat(column) * step + cell)
        let maxY = snap(CGFloat(row) * step + cell)
        return CGRect(x: minX, y: minY, width: max(1, maxX - minX), height: max(1, maxY - minY))
    }

    func coordinate(at point: CGPoint) -> StatsHeatmapCoordinate? {
        guard width > 0, point.x >= 0, point.y >= 0 else { return nil }
        // Hit-test against the same snapped squares the Canvas draws, so a
        // point inside a square always names that square.
        let guessColumn = Int(point.x / step)
        let guessRow = Int(point.y / step)
        guard guessColumn <= StatsHeatmap.weekCount, guessRow <= 7 else { return nil }
        let candidates = (max(0, guessColumn - 1)...min(StatsHeatmap.weekCount - 1, guessColumn + 1)).flatMap { column in
            (max(0, guessRow - 1)...min(6, guessRow + 1)).map { StatsHeatmapCoordinate(column: column, row: $0) }
        }
        // Inside a square first; in a gap, the square within half a gap.
        if let exact = candidates.first(where: { rect(column: $0.column, row: $0.row).contains(point) }) {
            return exact
        }
        return candidates.first {
            rect(column: $0.column, row: $0.row).insetBy(dx: -Self.gap / 2, dy: -Self.gap / 2).contains(point)
        }
    }

    private func snap(_ value: CGFloat) -> CGFloat {
        let scale = max(1, scale)
        return (value * scale).rounded() / scale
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
