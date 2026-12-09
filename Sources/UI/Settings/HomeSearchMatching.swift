import Darwin
import Foundation

// MARK: - Meeting list filtering

/// Foundation-pure matching for the Home meetings filter box.
///
/// The Home meetings list filter matches the user's query against each
/// meeting's metadata (title, a derived date string, and named speakers) so
/// filtering stays cheap and never reads transcript bodies off disk. The
/// decision lives here so it can be fast-tested; `HomeMeetingSearchIndex` and
/// `TranscriptedSettingsView` call in.
enum HomeMeetingListFilter {
    /// Returns true when every whitespace-separated token in `query` appears in
    /// at least one of `fields` (case- and diacritic-insensitive). An empty or
    /// whitespace-only query matches everything.
    static func matches(query: String, in fields: [String]) -> Bool {
        matches(tokens: tokens(in: query), haystack: haystack(for: fields))
    }

    /// The query split into the whitespace-separated tokens `matches` ANDs.
    static func tokens(in query: String) -> [String] {
        query
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
    }

    /// The single string `matches` searches for a set of fields. Callers that
    /// match one row against many queries (the Home search index) build it
    /// once per row.
    static func haystack(for fields: [String]) -> String {
        fields.joined(separator: "\n")
    }

    /// Returns lowercased ASCII if every UTF-8 byte in `text` is `< 0x80`, or
    /// `nil` when non-ASCII characters are present so callers fall back to
    /// Foundation's canonical Unicode case/diacritic-insensitive matching.
    static func foldASCII(_ text: String) -> String? {
        let bytes = text.utf8
        var hasUppercase = false
        for byte in bytes {
            if byte >= 0x80 { return nil }
            if byte >= 65 && byte <= 90 { hasUppercase = true }
        }
        guard hasUppercase else { return text }
        var out = [UInt8]()
        out.reserveCapacity(bytes.count)
        for byte in bytes {
            out.append((byte >= 65 && byte <= 90) ? (byte + 32) : byte)
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Fast ASCII-only substring match when both tokens and haystack are known
    /// lowercased ASCII from `foldASCII(_:)`.
    static func matchesFoldedASCII(tokens: [String], foldedHaystack: String) -> Bool {
        for token in tokens {
            if !asciiContains(haystack: foldedHaystack, needle: token) {
                return false
            }
        }
        return true
    }

    private static func asciiContains(haystack: String, needle: String) -> Bool {
        if needle.isEmpty { return true }
        if let matched = haystack.utf8.withContiguousStorageIfAvailable({ hBuf in
            needle.utf8.withContiguousStorageIfAvailable { nBuf in
                guard nBuf.count <= hBuf.count,
                      let hBase = hBuf.baseAddress,
                      let nBase = nBuf.baseAddress else {
                    return false
                }
                return memmem(hBase, hBuf.count, nBase, nBuf.count) != nil
            }
        }), let result = matched {
            return result
        }
        return haystack.contains(needle)
    }

    /// `matches(query:in:)` with the tokens and haystack prepared up front.
    /// No tokens matches everything.
    static func matches(tokens: [String], haystack: String) -> Bool {
        tokens.allSatisfy { token in
            haystack.range(
                of: token,
                options: [.caseInsensitive, .diacriticInsensitive]
            ) != nil
        }
    }

    /// Everything a saved meeting row can be found by: the shown and saved
    /// titles, date words, the named speakers, and the on-device line and
    /// summary when there are ones. Metadata only (frontmatter), never the
    /// transcript body.
    static func searchFields(for meeting: RecentMeetingItem) -> [String] {
        let titles = meeting.displayTitle == meeting.title ? [meeting.title] : [meeting.displayTitle, meeting.title]
        // An import is listed under the day it was imported, so that day's
        // words find it too, alongside its recording date's.
        let dateWords = meeting.listDate == meeting.date
            ? [dateSearchText(for: meeting.date)]
            : [dateSearchText(for: meeting.date), dateSearchText(for: meeting.listDate)]
        return titles + dateWords + meeting.speakerNames
            + [meeting.summaryLine, meeting.summary].compactMap { $0 }
    }

    /// Searchable date tokens for a meeting so users can filter by typing a
    /// month name, weekday, year, or numeric date fragment. Returns a single
    /// space-joined string suitable for inclusion in the field list.
    static func dateSearchText(for date: Date, calendar: Calendar = .current) -> String {
        dateSearchCache.text(for: date, calendar: calendar)
    }

    private static let dateSearchCache = DateSearchTextCache()
}

private final class DateSearchTextCache: @unchecked Sendable {
    private struct Key: Hashable {
        let day: Date
        let today: Date
        let calendarID: Calendar.Identifier
        let timeZoneID: String
        let localeID: String
    }

    private let lock = NSLock()
    private var entries: [Key: String] = [:]
    private var formatterCalendar: Calendar?
    private var formatterLocale: Locale?
    private let mediumFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = .current
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }()
    private let numericFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = .current
        f.dateStyle = .short
        f.timeStyle = .none
        return f
    }()

    func text(for date: Date, calendar: Calendar) -> String {
        let day = calendar.startOfDay(for: date)
        let today = calendar.startOfDay(for: Date())
        let resolvedLocale = calendar.locale ?? .current
        let key = Key(
            day: day,
            today: today,
            calendarID: calendar.identifier,
            timeZoneID: calendar.timeZone.identifier,
            localeID: resolvedLocale.identifier
        )
        lock.lock()
        defer { lock.unlock() }
        if let cached = entries[key] { return cached }
        // Assigning DateFormatter properties can invalidate its ICU state.
        // Keep it configured across misses with an unchanged context.
        if calendar == .autoupdatingCurrent || resolvedLocale == .autoupdatingCurrent
            || calendar.timeZone == .autoupdatingCurrent
            || formatterCalendar != calendar || formatterLocale != resolvedLocale {
            for formatter in [mediumFormatter, numericFormatter] {
                formatter.calendar = calendar
                formatter.timeZone = calendar.timeZone
                formatter.locale = resolvedLocale
            }
            formatterCalendar = calendar
            formatterLocale = resolvedLocale
        }
        let value = [
            HomeDaySectionLabel.label(for: day, calendar: calendar),
            mediumFormatter.string(from: date),
            numericFormatter.string(from: date)
        ].joined(separator: " ")
        if entries.count >= 512 {
            entries.removeAll(keepingCapacity: true)
        }
        entries[key] = value
        return value
    }
}
