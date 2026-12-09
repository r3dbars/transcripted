import Foundation

/// Renders Save my writing's day files, `Writing_<YYYY-MM-dd>.md`, exactly as
/// the phase 3 contract specifies (docs/capture-format.md once documented).
/// The shape follows the dictation day files: a header written once, then one
/// appended `## <h:mm a> - <title>` section per entry. Pure: no clock, no
/// disk. Not part of Tilde.
enum WritingDayFileFormatter {
    struct Section: Equatable, Sendable {
        let entryID: String
        /// The entry's first keystroke.
        let capturedAtMilliseconds: Int64
        let sourceAppName: String
        /// Omitted from the file when empty.
        let bundleIdentifier: String
        let wordCount: Int
        let characterCount: Int
        let acceptedWordCount: Int
        /// The settled, trimmed text.
        let text: String
    }

    static let fileNamePrefix = "Writing_"
    static let fileNameExtension = ".md"

    static func fileName(forMilliseconds milliseconds: Int64, timeZone: TimeZone) -> String {
        fileNamePrefix + dayStamp(date(milliseconds), timeZone: timeZone) + fileNameExtension
    }

    /// The frontmatter and the H1, written once when the file is created.
    static func dayHeader(forMilliseconds milliseconds: Int64, timeZone: TimeZone, locale: Locale) -> String {
        let captured = date(milliseconds)
        let day = formatDateStyle(.long, date: captured, timeZone: timeZone, locale: locale)
        let escapedTitle = "Writing for \(day)".replacingOccurrences(of: "\"", with: "'")
        return """
        ---
        title: "\(escapedTitle)"
        date: \(dayStamp(captured, timeZone: timeZone))
        capture_type: writing_day
        format_version: 1
        ---

        # Writing for \(day)
        """
    }

    static func section(_ section: Section, timeZone: TimeZone, locale: Locale) -> String {
        let captured = date(section.capturedAtMilliseconds)
        let headingTitle = title(
            for: section.text,
            capturedAt: captured,
            timeZone: timeZone,
            locale: locale
        ).replacingOccurrences(of: "\n", with: " ")
        let sourceApp = section.sourceAppName.replacingOccurrences(of: "\n", with: " ")
        let bundleLine = section.bundleIdentifier.isEmpty ? "" : "\nBundle ID: `\(section.bundleIdentifier)`"
        return """
        ## \(formatPOSIX("h:mm a", date: captured, timeZone: timeZone)) - \(headingTitle)

        Entry ID: `\(section.entryID)`
        Captured: \(iso8601UTC(milliseconds: section.capturedAtMilliseconds))
        Source app: \(sourceApp)\(bundleLine)
        Words: \(section.wordCount)
        Characters: \(section.characterCount)
        Accepted words: \(section.acceptedWordCount)

        \(body(section.text))
        """
    }

    /// A new file is the header then the section; later saves append the
    /// section only, after one blank line, like dictation day files. Bytes
    /// already in the file are kept exactly.
    static func contents(appending section: String, to existing: Data?, header: @autoclosure () -> String) -> Data {
        guard var data = existing, !data.isEmpty else {
            let resolvedHeader = header()
            var out = Data()
            out.reserveCapacity(resolvedHeader.utf8.count + 2 + section.utf8.count)
            out.append(contentsOf: resolvedHeader.utf8)
            out.append(0x0A)
            out.append(0x0A)
            out.append(contentsOf: section.utf8)
            return out
        }
        let needsSeparator = data.count < 2
            || data[data.index(data.endIndex, offsetBy: -2)] != 0x0A
            || data[data.index(before: data.endIndex)] != 0x0A
        data.reserveCapacity(data.count + (needsSeparator ? 2 : 0) + section.utf8.count)
        if needsSeparator {
            data.append(0x0A)
            data.append(0x0A)
        }
        data.append(contentsOf: section.utf8)
        return data
    }

    /// `writing-<yyyyMMdd>-<HHmmss>-<SSS>-<8 hex>`, local time.
    static func entryID(forMilliseconds milliseconds: Int64, hexSuffix: String, timeZone: TimeZone) -> String {
        let stamp = formatPOSIX("yyyyMMdd-HHmmss", date: date(milliseconds), timeZone: timeZone)
        return "writing-\(stamp)-\(threeDigitMilliseconds(milliseconds))-\(hexSuffix)"
    }

    /// The first ~7 words, or `Writing <MMM d> at <h:mm a>` for very short
    /// text (the dictation rule: under 10 characters).
    static func title(for text: String, capturedAt: Date, timeZone: TimeZone, locale: Locale) -> String {
        let candidate = text
            .replacingOccurrences(of: "\n", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .prefix(7)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if candidate.count >= 10 { return candidate }
        return "Writing \(formatLocalized("MMM d 'at' h:mm a", date: capturedAt, timeZone: timeZone, locale: locale))"
    }

    /// The body runs to the next `## ` heading, so a line of writing that
    /// starts with one (Markdown typed in a notes app) is escaped to stay text.
    static func body(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.hasPrefix("## ") ? "\\" + $0 : String($0) }
            .joined(separator: "\n")
    }

    /// ISO 8601 in UTC with exact milliseconds (never rounded through Double).
    static func iso8601UTC(milliseconds: Int64) -> String {
        let totalSeconds = wholeSeconds(milliseconds)
        let fraction = Int(milliseconds - totalSeconds * 1_000)
        let secondsPerDay: Int64 = 86_400
        var days = totalSeconds / secondsPerDay
        var secOfDay = totalSeconds % secondsPerDay
        if secOfDay < 0 {
            secOfDay += secondsPerDay
            days -= 1
        }
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp + (mp < 10 ? 3 : -9)
        let year = y + (month <= 2 ? 1 : 0)
        let hour = secOfDay / 3_600
        let minute = (secOfDay % 3_600) / 60
        let second = secOfDay % 60
        return String(
            format: "%04lld-%02lld-%02lldT%02lld:%02lld:%02lld.%03dZ",
            year, month, day, hour, minute, second, fraction
        )
    }

    private static func date(_ milliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(wholeSeconds(milliseconds)))
    }

    private static func wholeSeconds(_ milliseconds: Int64) -> Int64 {
        milliseconds >= 0 ? milliseconds / 1_000 : (milliseconds - 999) / 1_000
    }

    private static func threeDigitMilliseconds(_ milliseconds: Int64) -> String {
        let fraction = milliseconds - wholeSeconds(milliseconds) * 1_000
        return String(format: "%03d", Int(fraction))
    }

    private static func dayStamp(_ date: Date, timeZone: TimeZone) -> String {
        formatPOSIX("yyyy-MM-dd", date: date, timeZone: timeZone)
    }

    private struct FormatterCacheKey: Hashable {
        let kind: UInt8
        let format: String
        let styleRawValue: UInt
        let timeZoneIdentifier: String
        let timeZoneSeconds: Int
        let localeIdentifier: String
    }

    private static let formatterCacheLock = NSLock()
    private static var formatterCache: [FormatterCacheKey: DateFormatter] = [:]
    private static let posixLocale = Locale(identifier: "en_US_POSIX")
    private static let gregorianCalendar = Calendar(identifier: .gregorian)

    private static func formatPOSIX(_ format: String, date: Date, timeZone: TimeZone) -> String {
        let key = FormatterCacheKey(
            kind: 0,
            format: format,
            styleRawValue: 0,
            timeZoneIdentifier: timeZone.identifier,
            timeZoneSeconds: timeZone.secondsFromGMT(for: date),
            localeIdentifier: "en_US_POSIX"
        )
        return formatterCacheLock.withLock {
            let formatter: DateFormatter
            if let cached = formatterCache[key] {
                formatter = cached
            } else {
                if formatterCache.count >= 64 { formatterCache.removeAll(keepingCapacity: true) }
                let created = DateFormatter()
                created.locale = posixLocale
                created.calendar = gregorianCalendar
                created.timeZone = timeZone
                created.dateFormat = format
                formatterCache[key] = created
                formatter = created
            }
            return formatter.string(from: date)
        }
    }

    private static func formatLocalized(_ format: String, date: Date, timeZone: TimeZone, locale: Locale) -> String {
        let key = FormatterCacheKey(
            kind: 1,
            format: format,
            styleRawValue: 0,
            timeZoneIdentifier: timeZone.identifier,
            timeZoneSeconds: timeZone.secondsFromGMT(for: date),
            localeIdentifier: locale.identifier
        )
        return formatterCacheLock.withLock {
            let formatter: DateFormatter
            if let cached = formatterCache[key] {
                formatter = cached
            } else {
                if formatterCache.count >= 64 { formatterCache.removeAll(keepingCapacity: true) }
                let created = DateFormatter()
                created.locale = locale
                created.timeZone = timeZone
                created.dateFormat = format
                formatterCache[key] = created
                formatter = created
            }
            return formatter.string(from: date)
        }
    }

    private static func formatDateStyle(
        _ dateStyle: DateFormatter.Style,
        date: Date,
        timeZone: TimeZone,
        locale: Locale
    ) -> String {
        let key = FormatterCacheKey(
            kind: 2,
            format: "",
            styleRawValue: dateStyle.rawValue,
            timeZoneIdentifier: timeZone.identifier,
            timeZoneSeconds: timeZone.secondsFromGMT(for: date),
            localeIdentifier: locale.identifier
        )
        return formatterCacheLock.withLock {
            let formatter: DateFormatter
            if let cached = formatterCache[key] {
                formatter = cached
            } else {
                if formatterCache.count >= 64 { formatterCache.removeAll(keepingCapacity: true) }
                let created = DateFormatter()
                created.locale = locale
                created.timeZone = timeZone
                created.dateStyle = dateStyle
                created.timeStyle = .none
                formatterCache[key] = created
                formatter = created
            }
            return formatter.string(from: date)
        }
    }
}
