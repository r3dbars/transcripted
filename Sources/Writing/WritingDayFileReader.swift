import Foundation

/// Reads one Save my writing day file (`Writing_<YYYY-MM-dd>.md`) for the
/// Writing tab's "Today" list. The same grammar CaptureKit's
/// `CaptureMarkdownParser.parseWritingDay` reads (docs/capture-format.md):
/// one `## <h:mm a> - <title>` section per entry, then `Entry ID:`,
/// `Captured:`, `Source app:`, `Bundle ID:`, `Words:`, `Characters:` and
/// `Accepted words:` lines, a blank line, and the text. A body line the
/// writer escaped as `\## ` reads back as `## `.
///
/// Foundation only, so the root fast tests compile it. It never writes.
enum WritingDayFileReader {
    struct Entry: Equatable, Identifiable, Sendable {
        let id: String
        /// `Captured:`, the entry's first keystroke. `nil` when unreadable.
        let capturedAt: Date?
        let title: String
        let text: String
        let sourceAppName: String
        let wordCount: Int
        let acceptedWordCount: Int
    }

    struct Day: Equatable, Sendable {
        /// Newest first.
        let entries: [Entry]

        var wordCount: Int { entries.reduce(0) { $0 + $1.wordCount } }

        static let empty = Day(entries: [])
    }

    private final class FallbackISO8601Parser: @unchecked Sendable {
        private let lock = NSLock()
        private let withFraction: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }()
        private let plain: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            return formatter
        }()

        func date(from value: String) -> Date? {
            lock.lock()
            defer { lock.unlock() }
            if let date = withFraction.date(from: value) { return date }
            return plain.date(from: value)
        }
    }

    private static let fallbackISO8601 = FallbackISO8601Parser()

    /// `Writing_<YYYY-MM-dd>.md` for the day `date` falls in, in `timeZone`.
    static func fileName(for date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let year = comps.year ?? 1970
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        if year >= 0, year <= 9999, month >= 0, month <= 99, day >= 0, day <= 99 {
            let zero = UInt8(ascii: "0")
            let dash = UInt8(ascii: "-")
            let bytes: [UInt8] = [
                zero &+ UInt8(year / 1000),
                zero &+ UInt8((year / 100) % 10),
                zero &+ UInt8((year / 10) % 10),
                zero &+ UInt8(year % 10),
                dash,
                zero &+ UInt8(month / 10),
                zero &+ UInt8(month % 10),
                dash,
                zero &+ UInt8(day / 10),
                zero &+ UInt8(day % 10),
            ]
            return "Writing_\(String(decoding: bytes, as: UTF8.self)).md"
        }
        return String(format: "Writing_%04d-%02d-%02d.md", year, month, day)
    }

    /// A missing or unreadable file is an empty day.
    static func read(url: URL) -> Day {
        guard let data = try? Data(contentsOf: url),
              let content = String(data: data, encoding: .utf8) else { return .empty }
        return parse(content)
    }

    static func parse(_ content: String) -> Day {
        guard !content.isEmpty else { return .empty }
        let normalized = content.utf8.contains(0x0D)
            ? content.replacingOccurrences(of: "\r\n", with: "\n")
            : content

        let utf8 = normalized.utf8
        var lines: [Substring] = []
        lines.reserveCapacity(max(16, utf8.count / 48))
        var lineStart = utf8.startIndex
        if let offsets: [Int] = utf8.withContiguousStorageIfAvailable({ buf in
            var result: [Int] = []
            result.reserveCapacity(max(16, buf.count / 48))
            for i in 0..<buf.count where buf[i] == 0x0A {
                result.append(i)
            }
            return result
        }) {
            var prev = 0
            for nlOffset in offsets {
                let nlIdx = utf8.index(lineStart, offsetBy: nlOffset - prev)
                lines.append(normalized[lineStart..<nlIdx])
                lineStart = utf8.index(after: nlIdx)
                prev = nlOffset + 1
            }
            lines.append(normalized[lineStart..<utf8.endIndex])
        } else {
            var idx = lineStart
            while idx < utf8.endIndex {
                if utf8[idx] == 0x0A {
                    lines.append(normalized[lineStart..<idx])
                    idx = utf8.index(after: idx)
                    lineStart = idx
                } else {
                    idx = utf8.index(after: idx)
                }
            }
            lines.append(normalized[lineStart..<utf8.endIndex])
        }

        var entries: [Entry] = []
        var sectionStart: Int?
        var inFrontmatter = false

        for index in lines.indices {
            let line = lines[index]
            if index == 0, line == "---" {
                inFrontmatter = true
                continue
            }
            if inFrontmatter {
                if line == "---" { inFrontmatter = false }
                continue
            }
            if line.hasPrefix("## ") {
                if let start = sectionStart, let parsed = entry(from: lines[start..<index]) {
                    entries.append(parsed)
                }
                sectionStart = index
            }
        }
        if let start = sectionStart, let parsed = entry(from: lines[start..<lines.endIndex]) {
            entries.append(parsed)
        }

        return Day(entries: entries.sorted { newer($0, than: $1) })
    }

    private static func trimmedSpaces(_ s: Substring) -> Substring {
        let utf8 = s.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end {
            let b = utf8[start]
            if b == 0x20 || b == 0x09 {
                start = utf8.index(after: start)
            } else {
                break
            }
        }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if b == 0x20 || b == 0x09 {
                end = prev
            } else {
                break
            }
        }
        if start < end, utf8[start] >= 0x80 || utf8[utf8.index(before: end)] >= 0x80 {
            return s[start..<end].trimmingCharacters(in: .whitespaces)[...]
        }
        return s[start..<end]
    }

    private static func trimmedWhitespacesAndNewlines(_ s: String) -> String {
        let utf8 = s.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end {
            let b = utf8[start]
            if b == 0x20 || (b >= 0x09 && b <= 0x0D) {
                start = utf8.index(after: start)
            } else {
                break
            }
        }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if b == 0x20 || (b >= 0x09 && b <= 0x0D) {
                end = prev
            } else {
                break
            }
        }
        if start < end, utf8[start] >= 0x80 || utf8[utf8.index(before: end)] >= 0x80 {
            return String(s[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if start == utf8.startIndex && end == utf8.endIndex { return s }
        return String(s[start..<end])
    }

    private static func entry(from lines: ArraySlice<Substring>) -> Entry? {
        guard let heading = lines.first, heading.hasPrefix("## ") else { return nil }
        let headingText = heading.dropFirst(3)
        let titleSlice: Substring
        if let separator = headingText.range(of: " - ") {
            titleSlice = headingText[separator.upperBound...]
        } else {
            titleSlice = ""
        }

        var entryID = ""
        var captured = ""
        var sourceApp: String?
        var words = 0
        var acceptedWords = 0
        var bodyLines: [Substring] = []
        var inBody = false
        var sawMetadata = false

        @inline(__always)
        func value(_ line: Substring, _ keyCount: Int) -> Substring {
            trimmedSpaces(line.dropFirst(keyCount))
        }

        for line in lines.dropFirst() {
            let trimmed = trimmedSpaces(line)
            if trimmed.isEmpty {
                if !inBody, sawMetadata {
                    inBody = true
                } else if inBody {
                    bodyLines.append("")
                }
                continue
            }
            if inBody {
                bodyLines.append(line.hasPrefix("\\## ") ? line.dropFirst() : line)
                continue
            }
            if trimmed.hasPrefix("Entry ID:") {
                sawMetadata = true
                var idSlice = value(trimmed, 9)
                while idSlice.first == "`" { idSlice = idSlice.dropFirst() }
                while idSlice.last == "`" { idSlice = idSlice.dropLast() }
                entryID = String(idSlice)
            } else if trimmed.hasPrefix("Captured:") {
                sawMetadata = true
                captured = String(value(trimmed, 9))
            } else if trimmed.hasPrefix("Source app:") {
                sawMetadata = true
                sourceApp = String(value(trimmed, 11))
            } else if trimmed.hasPrefix("Bundle ID:") || trimmed.hasPrefix("Characters:") {
                sawMetadata = true
            } else if trimmed.hasPrefix("Words:") {
                sawMetadata = true
                words = Int(value(trimmed, 6)) ?? 0
            } else if trimmed.hasPrefix("Accepted words:") {
                sawMetadata = true
                acceptedWords = Int(value(trimmed, 15)) ?? 0
            } else if !sawMetadata {
                inBody = true
                bodyLines.append(line)
            }
        }

        let text = trimmedWhitespacesAndNewlines(bodyLines.joined(separator: "\n"))
        let headingString = String(headingText)
        return Entry(
            id: entryID.isEmpty ? headingString : entryID,
            capturedAt: capturedDate(captured),
            title: titleSlice.isEmpty ? headingString : String(titleSlice),
            text: text,
            sourceAppName: (sourceApp?.isEmpty == false ? sourceApp : nil) ?? "Unknown",
            wordCount: words > 0 ? words : text.split(whereSeparator: \.isWhitespace).count,
            acceptedWordCount: max(0, acceptedWords)
        )
    }

    /// `Captured:` is ISO 8601 UTC with milliseconds; older or hand-edited
    /// files may drop them.
    static func capturedDate(_ value: String) -> Date? {
        guard !value.isEmpty else { return nil }
        if let fast = parseFastISO8601(value) {
            return fast
        }
        return fallbackISO8601.date(from: value)
    }

    private static func parseFastISO8601(_ value: String) -> Date? {
        if let result = value.utf8.withContiguousStorageIfAvailable({ parseFastISO8601Bytes($0) }) {
            return result
        }
        let bytes = Array(value.utf8)
        return bytes.withUnsafeBufferPointer { parseFastISO8601Bytes($0) }
    }

    private static func parseFastISO8601Bytes(_ bytes: UnsafeBufferPointer<UInt8>) -> Date? {
        let count = bytes.count
        // Minimum valid form: YYYY-MM-DDTHH:MM:SSZ (20 bytes)
        guard count >= 20 else { return nil }

        @inline(__always)
        func digit(_ index: Int) -> Int? {
            let b = bytes[index]
            guard b >= 0x30 && b <= 0x39 else { return nil }
            return Int(b - 0x30)
        }

        guard bytes[4] == 0x2D, bytes[7] == 0x2D,
              (bytes[10] == 0x54 || bytes[10] == 0x74),
              bytes[13] == 0x3A, bytes[16] == 0x3A,
              let y0 = digit(0), let y1 = digit(1), let y2 = digit(2), let y3 = digit(3),
              let m0 = digit(5), let m1 = digit(6),
              let d0 = digit(8), let d1 = digit(9),
              let h0 = digit(11), let h1 = digit(12),
              let mi0 = digit(14), let mi1 = digit(15),
              let s0 = digit(17), let s1 = digit(18) else {
            return nil
        }

        let year = y0 * 1000 + y1 * 100 + y2 * 10 + y3
        let month = m0 * 10 + m1
        let day = d0 * 10 + d1
        let hour = h0 * 10 + h1
        let minute = mi0 * 10 + mi1
        let second = s0 * 10 + s1

        guard month >= 1 && month <= 12,
              hour <= 23, minute <= 59, second <= 59 else {
            return nil
        }
        let maxDay: Int
        switch month {
        case 2:
            let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            maxDay = isLeap ? 29 : 28
        case 4, 6, 9, 11:
            maxDay = 30
        default:
            maxDay = 31
        }
        guard day >= 1 && day <= maxDay else { return nil }

        var pos = 19
        var millis = 0
        if pos < count && bytes[pos] == 0x2E {
            pos += 1
            var fracDigits = 0
            var scale = 100
            while pos < count, let d = digit(pos) {
                fracDigits += 1
                if fracDigits > 3 { return nil }
                millis += d * scale
                scale /= 10
                pos += 1
            }
            guard fracDigits > 0 else { return nil }
        }

        let tzOffsetSeconds: Int
        guard pos < count else { return nil }
        let tzByte = bytes[pos]
        if tzByte == 0x5A || tzByte == 0x7A {
            guard pos + 1 == count else { return nil }
            tzOffsetSeconds = 0
        } else if tzByte == 0x2B || tzByte == 0x2D {
            guard pos + 6 == count, bytes[pos + 3] == 0x3A,
                  let th0 = digit(pos + 1), let th1 = digit(pos + 2),
                  let tm0 = digit(pos + 4), let tm1 = digit(pos + 5) else {
                return nil
            }
            let tzHour = th0 * 10 + th1
            let tzMinute = tm0 * 10 + tm1
            guard tzHour <= 23, tzMinute <= 59 else { return nil }
            let magnitude = tzHour * 3600 + tzMinute * 60
            tzOffsetSeconds = tzByte == 0x2B ? magnitude : -magnitude
        } else {
            return nil
        }

        // Exact Gregorian civil date to days since 1970-01-01 (Howard Hinnant).
        let y = year - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mPrime = month + (month > 2 ? -3 : 9)
        let doy = (153 * mPrime + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let daysSinceEpoch = era * 146_097 + doe - 719_468

        let wholeSeconds = Int64(daysSinceEpoch) * 86_400
            + Int64(hour * 3600 + minute * 60 + second - tzOffsetSeconds)
        return Date(timeIntervalSince1970: Double(wholeSeconds) + Double(millis) / 1000.0)
    }

    /// Newest first; entries without a readable time go last, in file order.
    private static func newer(_ lhs: Entry, than rhs: Entry) -> Bool {
        switch (lhs.capturedAt, rhs.capturedAt) {
        case let (left?, right?): return left > right
        case (_?, nil): return true
        default: return false
        }
    }
}
