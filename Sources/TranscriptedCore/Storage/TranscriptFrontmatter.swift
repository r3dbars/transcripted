import Foundation

/// Small, shared parser for Transcripted's Markdown YAML frontmatter.
///
/// This is intentionally not a general YAML parser. It handles the flat
/// `key: value` fields Transcripted writes and leaves richer blocks, like
/// `speakers:`, to callers that need the original frontmatter lines.
public struct TranscriptFrontmatterDocument: Sendable {
    public let lines: [String]
    public let values: [String: String]
    public let body: String

    public init(lines: [String], values: [String: String], body: String) {
        self.lines = lines
        self.values = values
        self.body = body
    }
}

public enum TranscriptFrontmatter {
    public static let previewByteLimit = 64 * 1024
    public static let maximumFrontmatterByteLimit = 512 * 1024

    private static let recordedAtFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    private static let formatterQueue = DispatchQueue(label: "TranscriptedCore.TranscriptFrontmatter.formatters")

    /// `imported_at` is an absolute UTC instant (ISO 8601, whole seconds),
    /// unlike the local `date:`/`time:` pair.
    private static let importedAtFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    public static func formatImportedAt(_ date: Date) -> String {
        formatterQueue.sync { importedAtFormatter.string(from: date) }
    }

    /// The flat key a saved meeting's star is written under (`starred: true`).
    /// Absent, or anything other than `true`, means not starred.
    public static let starredKey = "starred"

    public static func isStarred(values: [String: String]) -> Bool {
        values[starredKey]?.lowercased() == "true"
    }

    /// The flat key Rename writes when a person chose a meeting's `title:`
    /// (`title_set_by_user: true`). A replacement save carries it over.
    public static let titleSetByUserKey = "title_set_by_user"

    public static func isTitleSetByUser(values: [String: String]) -> Bool {
        values[titleSetByUserKey]?.lowercased() == "true"
    }

    /// Local meeting metadata: an app bundle ID, or a known browser call
    /// whose host app could not be attributed.
    public static let sourceAppKey = "source_app"
    public static let browserCallSourceApp = "browser-call"

    public static func sourceApp(values: [String: String]) -> String? {
        validSourceApp(values[sourceAppKey])
    }

    static func validSourceApp(_ value: String?) -> String? {
        guard let value else { return nil }
        if value == browserCallSourceApp { return value }
        let components = value.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count > 1, value.utf8.count <= 255,
              components.allSatisfy({ part in
                  !part.isEmpty && part.utf8.allSatisfy {
                      (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
                  }
              }) else { return nil }
        return value
    }

    /// When an imported file was transcribed, or nil for live meetings and
    /// files saved before the key existed.
    public static func importedAt(values: [String: String]) -> Date? {
        guard let raw = values["imported_at"], !raw.isEmpty else { return nil }
        return formatterQueue.sync { importedAtFormatter.date(from: raw) }
    }

    public static func document(in raw: String) -> TranscriptFrontmatterDocument? {
        guard raw.hasPrefix("---\n"),
              let endRange = raw.range(
                of: "\n---\n",
                range: raw.index(raw.startIndex, offsetBy: 4)..<raw.endIndex
              ) else {
            return nil
        }

        let frontmatterText = String(raw[raw.index(raw.startIndex, offsetBy: 4)..<endRange.lowerBound])
        let lines = frontmatterText.components(separatedBy: "\n")
        return TranscriptFrontmatterDocument(
            lines: lines,
            values: values(from: lines),
            body: String(raw[endRange.upperBound...])
        )
    }

    public static func body(in raw: String) -> String? {
        document(in: raw)?.body
    }

    public static func lines(in raw: String) -> [String]? {
        document(in: raw)?.lines
    }

    public static func values(in raw: String) -> [String: String]? {
        document(in: raw)?.values
    }

    public static func values(from lines: [String]) -> [String: String] {
        var values: [String: String] = [:]

        for line in lines {
            guard line.first?.isWhitespace != true else { continue }

            let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }

            values[parts[0].trimmingCharacters(in: .whitespaces)] = unquoteYAMLScalar(parts[1])
        }

        return values
    }

    public static func readDocument(
        from url: URL,
        byteLimit: Int = previewByteLimit
    ) throws -> TranscriptFrontmatterDocument? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let readLimit = maximumFrontmatterByteLimit
        let chunkSize = max(1, min(byteLimit, previewByteLimit))
        let openingDelimiter = Data("---\n".utf8)
        let closingDelimiter = Data("\n---\n".utf8)
        var data = Data()
        var didValidateOpeningDelimiter = false
        var nextClosingDelimiterSearchOffset = openingDelimiter.count

        while data.count < readLimit {
            let remaining = readLimit - data.count
            guard let chunk = try autoreleasepool(invoking: {
                try handle.read(upToCount: min(chunkSize, remaining))
            }), !chunk.isEmpty else {
                break
            }
            data.append(chunk)

            if !didValidateOpeningDelimiter, data.count >= openingDelimiter.count {
                guard data.starts(with: openingDelimiter) else { return nil }
                didValidateOpeningDelimiter = true
            }
            guard didValidateOpeningDelimiter else { continue }

            let searchStart = min(nextClosingDelimiterSearchOffset, data.count)
            if data.range(
                of: closingDelimiter,
                in: searchStart..<data.endIndex
            ) != nil {
                // Decode once, after the complete delimiter is present. Besides
                // preserving UTF-8 split across chunks, this avoids repeatedly
                // decoding and parsing the whole growing prefix.
                let raw = String(decoding: data, as: UTF8.self)
                return document(in: raw)
            }

            nextClosingDelimiterSearchOffset = max(
                openingDelimiter.count,
                data.count - (closingDelimiter.count - 1)
            )
        }

        return nil
    }

    public static func readValues(
        from url: URL,
        byteLimit: Int = previewByteLimit
    ) throws -> [String: String]? {
        try readDocument(from: url, byteLimit: byteLimit)?.values
    }

    /// Resolve the capture identity from parsed frontmatter values, preferring
    /// `transcript_id` and falling back to the legacy `capture_id` key. Shared
    /// so callers cannot drift on the fallback order.
    public static func captureID(in values: [String: String]) -> UUID? {
        (values["transcript_id"] ?? values["capture_id"])
            .flatMap(UUID.init(uuidString:))
    }

    /// Upper bound for a single `duration:` component, chosen so the largest
    /// possible `h*3600 + m*60 + s` stays trivially inside `Int`. Mirrors the
    /// same ceiling in CaptureMarkdownParser's copy of this parse.
    private static let maxDurationComponent = 1_000_000

    public static func durationSeconds(from value: String?) -> Int? {
        guard let value else { return nil }

        let rawParts = value.split(separator: ":", omittingEmptySubsequences: false)
        let parts = rawParts.compactMap { Int($0) }
        guard parts.count == rawParts.count else { return nil }
        // Bounded above as well as below: parts are only implicitly limited by
        // `Int()` parsing, so a corrupted `duration:` like
        // "200000000000000000:00" would overflow the *60 / *3600 multiply
        // below and trap. This runs over every capture file during the Home
        // scan, so one bad file would take down the app. A day is 86,400s.
        guard parts.allSatisfy({ $0 >= 0 && $0 <= maxDurationComponent }) else { return nil }

        switch parts.count {
        case 1:
            return parts[0]
        case 2:
            return parts[0] * 60 + parts[1]
        case 3:
            return parts[0] * 3600 + parts[1] * 60 + parts[2]
        default:
            return nil
        }
    }

    public static func recordedAt(values: [String: String]) -> Date? {
        guard let date = values["date"] else { return nil }
        let time = values["time"] ?? "00:00:00"

        return formatterQueue.sync {
            recordedAtFormatter.date(from: "\(date) \(time)")
        }
    }

    public static func recordedAt(in raw: String) -> Date? {
        guard let values = values(in: raw) else { return nil }
        return recordedAt(values: values)
    }

    public static func date(values: [String: String]) -> Date? {
        guard let date = values["date"] else { return nil }

        return formatterQueue.sync {
            DateFormattingHelper.parseDayStamp(date)
        }
    }

    public static func date(in raw: String) -> Date? {
        guard let values = values(in: raw) else { return nil }
        return date(values: values)
    }

    /// Wrap a value as a YAML double-quoted scalar. `unquoteYAMLScalar`
    /// reverses it.
    public static func quotedYAMLScalar(_ value: String) -> String {
        "\"\(escapeYAML(value))\""
    }

    /// Escape special characters for safe YAML string interpolation.
    /// Security: YAML double-quoted scalars prohibit raw newlines/tabs — an unescaped \n
    /// ends the scalar value, letting subsequent text be parsed as additional YAML keys.
    /// Characters a strict reader rejects are filtered first (`yamlPrintable`).
    static func escapeYAML(_ s: String) -> String {
        yamlPrintable(s).replacingOccurrences(of: "\\", with: "\\\\")
         .replacingOccurrences(of: "\"", with: "\\\"")
         .replacingOccurrences(of: "\n", with: "\\n")
         .replacingOccurrences(of: "\r", with: "\\r")
         .replacingOccurrences(of: "\t", with: "\\t")
    }

    /// Text a strict YAML reader accepts inside double quotes once
    /// `escapeYAML` has escaped it: U+0085, U+2028 and U+2029 (line breaks to
    /// YAML) become spaces, the byte-order mark is dropped, and so is every
    /// other character outside YAML 1.2's printable set (control characters,
    /// U+FFFE, U+FFFF). `\n`, `\r` and `\t` stay for `escapeYAML` to escape.
    public static func yamlPrintable(_ value: String) -> String {
        guard value.unicodeScalars.contains(where: needsYAMLPrintableFilter) else { return value }
        var scalars = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x85, 0x2028, 0x2029:
                scalars.append(" ")
            case 0xFEFF:
                continue
            default:
                if isYAMLPrintable(scalar) { scalars.append(scalar) }
            }
        }
        return String(scalars)
    }

    private static func needsYAMLPrintableFilter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x85, 0x2028, 0x2029, 0xFEFF: return true
        default: return !isYAMLPrintable(scalar)
        }
    }

    /// YAML 1.2 `c-printable`. Surrogates can't occur in a Swift scalar.
    private static func isYAMLPrintable(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09, 0x0A, 0x0D, 0x20...0x7E, 0x85, 0xA0...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF:
            return true
        default:
            return false
        }
    }

    /// Decode a YAML double-quoted scalar (`\"`, `\\`, `\n`, `\r`, `\t`).
    /// Anything that isn't one whole quoted scalar comes back trimmed and
    /// otherwise unchanged.
    public static func unquoteYAMLScalar(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard trimmed.first == "\"",
              let decoded = decodeYAMLQuoted(trimmed, from: trimmed.index(after: trimmed.startIndex)),
              decoded.end == trimmed.endIndex else {
            return trimmed
        }
        return decoded.value
    }

    /// Decode a double-quoted scalar whose opening quote sits just before
    /// `start`. Returns the value and the index after the closing quote, or
    /// nil when the closing quote is missing.
    static func decodeYAMLQuoted(_ text: String, from start: String.Index) -> (value: String, end: String.Index)? {
        var index = start
        var result = ""
        while index < text.endIndex {
            let c = text[index]
            index = text.index(after: index)
            if c == "\\" && index < text.endIndex {
                let next = text[index]
                index = text.index(after: index)
                switch next {
                case "\"": result.append("\"")
                case "\\": result.append("\\")
                case "n":  result.append("\n")
                case "r":  result.append("\r")
                case "t":  result.append("\t")
                default:
                    result.append("\\")
                    result.append(next)
                }
            } else if c == "\"" {
                return (result, index)
            } else {
                result.append(c)
            }
        }
        return nil
    }
}
