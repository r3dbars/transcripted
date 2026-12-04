import Foundation

// Foundation-pure numbers and copy for the Stats page (stored under the
// `.today` page id). Everything here is computed from local capture files
// only: meeting dates and durations, dictation day files, and optional
// writing day files. No SwiftUI, so it runs in the fast tests. The Stats
// numbers themselves are built in `StatsPresentation.swift`.

/// One saved meeting, reduced to what Stats counts.
struct TodayMeetingFact: Equatable, Sendable {
    let date: Date
    /// Recorded length in seconds; nil when the transcript has no duration.
    let durationSeconds: Int?
    /// `recorded_at` with its offset, when the file has one. Stats counts the
    /// meeting on the day it was recorded there; without it, `date`'s day in
    /// the current time zone.
    var recordedAt: CaptureRecordedAt? = nil
}

/// Saved dictations on one calendar day, read from that day's file.
struct TodayDictationDayFact: Equatable, Sendable {
    let day: Date
    let entries: Int
    let words: Int
}

/// One saved writing entry, read from a `Writing_<date>.md` day file.
struct TodayWritingFact: Equatable, Sendable {
    let entryID: String
    let date: Date
    let appName: String
    let words: Int
    let acceptedWords: Int
    let text: String
}

/// Lightweight per-file summary of a `Writing_<date>.md` day file, cached
/// instead of retaining full entry body text in memory.
struct TodayWritingDaySummary: Equatable, Sendable {
    let day: Date
    let entryCount: Int
    let wordCount: Int
    let latestEntryDate: Date?
}

// MARK: - Recent activity

struct TodayRecentItem: Equatable, Identifiable, Sendable {
    enum Kind: Equatable, Sendable {
        case meeting
        case dictation
        case writing
    }

    let kind: Kind
    let id: String
    let title: String
    let date: Date
    let durationSeconds: Int?
    /// Meeting transcript to reveal on the Meetings page, or a writing
    /// entry's day file; nil for dictations.
    let transcriptURL: URL?
    /// The first lines of what was said or written.
    var preview: String? = nil
    /// Where it was written ("Slack"); writing only.
    var appName: String? = nil
    var words: Int? = nil
    /// Words that came from accepted suggestions; writing only.
    var acceptedWords: Int? = nil
}

// MARK: - Writing day files

/// Reads Save my writing's `Writing_<YYYY-MM-dd>.md` day files (the format in
/// docs/capture-format.md). Pure text in, entries out.
enum TodayWritingParser {
    static func entries(fromDayFile contents: String) -> [TodayWritingFact] {
        var facts: [TodayWritingFact] = []
        let normalized = contents.replacingOccurrences(of: "\r\n", with: "\n")
        for chunk in normalized.components(separatedBy: "\n## ").dropFirst() {
            var lines = chunk.components(separatedBy: "\n")
            lines.removeFirst()  // the heading
            var fields: [String: String] = [:]
            var index = 0
            while index < lines.count, lines[index].trimmingCharacters(in: .whitespaces).isEmpty { index += 1 }
            while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                let line = lines[index]
                if let colon = line.range(of: ": ") {
                    fields[String(line[..<colon.lowerBound])] = String(line[colon.upperBound...])
                        .trimmingCharacters(in: CharacterSet(charactersIn: "` "))
                }
                index += 1
            }
            guard let captured = fields["Captured"].flatMap(parseDate) else { continue }
            let body = lines[index...]
                .map { $0.hasPrefix("\\## ") ? String($0.dropFirst()) : $0 }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            facts.append(TodayWritingFact(
                entryID: fields["Entry ID"] ?? "writing-\(captured.timeIntervalSince1970)",
                date: captured,
                appName: fields["Source app"].flatMap { $0.isEmpty ? nil : $0 } ?? "Unknown app",
                words: fields["Words"].flatMap { Int($0) } ?? body.split(whereSeparator: \.isWhitespace).count,
                acceptedWords: fields["Accepted words"].flatMap { Int($0) } ?? 0,
                text: body
            ))
        }
        return facts
    }

    // Sendable value types: no shared mutable formatter, and no ICU
    // formatter built per entry.
    private static let fractionalStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let plainStyle = Date.ISO8601FormatStyle()

    private static func parseDate(_ value: String) -> Date? {
        guard let parsed = (try? fractionalStyle.parse(value)) ?? (try? plainStyle.parse(value)) else { return nil }
        return Date(timeIntervalSince1970: (parsed.timeIntervalSince1970 * 1_000).rounded() / 1_000)
    }

    static func daySummary(fromDayFile contents: String, day: Date) -> TodayWritingDaySummary {
        let parsed = entries(fromDayFile: contents)
        let wordCount = parsed.reduce(0) { $0 + max(0, $1.words) }
        let latestEntryDate = parsed.map(\.date).max()
        return TodayWritingDaySummary(
            day: day,
            entryCount: parsed.count,
            wordCount: wordCount,
            latestEntryDate: latestEntryDate
        )
    }

    static func title(for text: String, maxLength: Int = 70) -> String {
        let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !collapsed.isEmpty else { return "Writing" }
        guard collapsed.count > maxLength else { return collapsed }
        return collapsed.prefix(maxLength).trimmingCharacters(in: .whitespaces) + "\u{2026}"
    }
}

enum TodayRecentActivity {
    /// How many latest captures the snapshot keeps.
    static let pageSize = 10

    /// Newest first across every kind.
    static func merge(
        meetings: [TodayRecentItem],
        dictations: [TodayRecentItem],
        writing: [TodayRecentItem] = [],
        limit: Int = pageSize
    ) -> [TodayRecentItem] {
        Array((meetings + dictations + writing).sorted { $0.date > $1.date }.prefix(max(0, limit)))
    }

    /// One-line title for a dictation row: the spoken text, quoted and
    /// trimmed, falling back to the saved heading title.
    static func dictationTitle(text: String, fallback: String, maxLength: Int = 90) -> String {
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else {
            let trimmedFallback = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmedFallback.isEmpty ? "Dictation" : trimmedFallback
        }
        guard collapsed.count > maxLength else { return "\u{201C}\(collapsed)\u{201D}" }
        let cut = collapsed.prefix(maxLength).trimmingCharacters(in: .whitespaces)
        return "\u{201C}\(cut)\u{2026}\u{201D}"
    }
}

// MARK: - Copy

enum TodayCopy {
    /// "0m", "42m", "1h", "1h 48m".
    static func duration(minutes: Int) -> String {
        let clamped = max(0, minutes)
        let hours = clamped / 60
        let rest = clamped % 60
        if hours == 0 { return "\(rest)m" }
        if rest == 0 { return "\(hours)h" }
        return "\(hours)h \(rest)m"
    }

    /// Compact duration from real seconds: `"< 1m"` for positive sub-minute
    /// durations, otherwise rounded minutes via `duration(minutes:)`.
    static func duration(seconds: TimeInterval) -> String {
        guard seconds > 0 else { return "0m" }
        if seconds < 60 { return "< 1m" }
        return duration(minutes: Int((seconds / 60).rounded()))
    }

    static func count(_ value: Int, singular: String, plural: String) -> String {
        let number = TodayFormatterCache.decimalString(max(0, value))
        return "\(number) \(value == 1 ? singular : plural)"
    }

    static func words(_ value: Int) -> String {
        let number = TodayFormatterCache.decimalString(max(0, value))
        return "\(number) \(value == 1 ? "word" : "words")"
    }

    /// "Thursday, September 24".
    static func dateLine(for date: Date, locale: Locale = .current, calendar: Calendar = .current) -> String {
        TodayFormatterCache.string(from: date, template: "EEEEMMMMd", locale: locale, calendar: calendar)
    }

    /// "Thu".
    static func weekdayShort(for date: Date, locale: Locale = .current, calendar: Calendar = .current) -> String {
        TodayFormatterCache.string(from: date, template: "EEE", locale: locale, calendar: calendar)
    }

    /// "24".
    static func dayNumber(for date: Date, calendar: Calendar = .current) -> String {
        "\(calendar.component(.day, from: date))"
    }

    /// "Sep 24".
    static func shortDate(for date: Date, locale: Locale = .current, calendar: Calendar = .current) -> String {
        TodayFormatterCache.string(from: date, template: "MMMd", locale: locale, calendar: calendar)
    }

}

// MARK: - Day rollover

/// Calendar-day helpers for Stats' midnight rollover leaf.
enum TodayClockPolicy {
    static func dayKey(_ date: Date, calendar: Calendar = .current) -> Date {
        calendar.startOfDay(for: date)
    }

    /// Adds whole calendar days and re-normalizes with `startOfDay(for:)` so
    /// time zones whose DST transition skips 00:00 (e.g. America/Santiago)
    /// stay aligned with `startOfDay` keys.
    static func startOfDay(addingDays offset: Int, to day: Date, calendar: Calendar = .current) -> Date? {
        guard let shifted = calendar.date(byAdding: .day, value: offset, to: day) else { return nil }
        return calendar.startOfDay(for: shifted)
    }

    static func nextMidnight(after date: Date, calendar: Calendar = .current) -> Date {
        let start = calendar.startOfDay(for: date)
        return startOfDay(addingDays: 1, to: start, calendar: calendar) ?? start.addingTimeInterval(86_400)
    }

    /// True when the snapshot's calendar day is not the local day of `now`.
    /// A never-built snapshot (`distantPast`) always needs a refresh.
    static func needsRollover(
        storedDay: Date,
        now: Date,
        calendar: Calendar = .current
    ) -> Bool {
        !calendar.isDate(storedDay, inSameDayAs: now)
    }
}

/// Reused Foundation formatters keyed by template, locale, calendar and time zone.
enum TodayFormatterCache {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var dateFormatters: [String: DateFormatter] = [:]
    nonisolated(unsafe) private static var decimalFormatters: [String: NumberFormatter] = [:]

    static func string(from date: Date, template: String, locale: Locale, calendar: Calendar) -> String {
        let key = [template, locale.identifier, "\(calendar.identifier)", calendar.timeZone.identifier]
            .joined(separator: "|")
        lock.lock()
        let formatter: DateFormatter
        if let cached = dateFormatters[key] {
            formatter = cached
        } else {
            formatter = DateFormatter()
            formatter.locale = locale
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.setLocalizedDateFormatFromTemplate(template)
            dateFormatters[key] = formatter
        }
        lock.unlock()
        return formatter.string(from: date)
    }

    static func decimalString(_ value: Int, locale: Locale = .current) -> String {
        lock.lock()
        let formatter: NumberFormatter
        if let cached = decimalFormatters[locale.identifier] {
            formatter = cached
        } else {
            formatter = NumberFormatter()
            formatter.locale = locale
            formatter.numberStyle = .decimal
            decimalFormatters[locale.identifier] = formatter
        }
        lock.unlock()
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }
}
