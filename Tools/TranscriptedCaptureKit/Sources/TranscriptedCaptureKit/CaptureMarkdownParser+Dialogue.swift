import Foundation

// `format_version: 2` meeting bodies: `[MM:SS] **Speaker:** text` rows whose
// channel comes from the frontmatter `speakers:` rows, and `recorded_at`.
// See docs/capture-format.md.
extension CaptureMarkdownParser {
    /// Local "YYYY-MM-DDTHH:MM:SS": `date` + `time`, else the local part of
    /// `recorded_at` (`2026-11-26T19:58:41-06:00`).
    static func localDateTime(_ values: [String: String]) -> String {
        if let date = values["date"] {
            return "\(date)T\(values["time"] ?? "00:00:00")"
        }
        if let recordedAt = values["recorded_at"], recordedAt.count >= 19 {
            let local = String(recordedAt.prefix(19))
            let shape = #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$"#
            if local.range(of: shape, options: .regularExpression) != nil { return local }
        }
        return "1970-01-01T00:00:00"
    }

    /// Display name to `Mic` / `System` for v2 rows (`[01:43] **You:** text`):
    /// the one channel the name's `speakers:` rows use; with none or both,
    /// `You` is the mic and anyone else the call (docs/capture-format.md).
    static func dialogueChannelsByName(_ speakers: [ParsedFrontmatterSpeaker]) -> [String: Set<String>] {
        var channels: [String: Set<String>] = [:]
        for speaker in speakers {
            let channel = speaker.channel == "mic" ? "Mic" : "System"
            channels[unwrapSpeakerLabel(speaker.name), default: []].insert(channel)
        }
        return channels
    }

    /// v2: `[MM:SS] **Speaker:** text` (or `**Mic/Speaker:**` when the name
    /// alone can't tell the channel).
    static func parseDialogueTranscriptEntry(
        _ chunk: Substring,
        channels: [String: Set<String>]
    ) -> ParsedTranscriptEntry? {
        func trimSpaces(_ slice: Substring) -> Substring {
            var s = slice.startIndex
            var e = slice.endIndex
            while s < e, slice[s] == " " || slice[s] == "\t" { s = slice.index(after: s) }
            while e > s {
                let prev = slice.index(before: e)
                if slice[prev] == " " || slice[prev] == "\t" { e = prev } else { break }
            }
            return slice[s..<e]
        }

        // Fast path: single-line chunk (almost every v2 utterance has no inner newline).
        let header: Substring
        var extraLines: [Substring] = []
        if let firstNewline = chunk.firstIndex(of: "\n") {
            var foundHeader: Substring?
            var cursor = chunk.startIndex
            while cursor < chunk.endIndex {
                let lineEnd = chunk[cursor...].firstIndex(of: "\n") ?? chunk.endIndex
                let trimmed = trimSpaces(chunk[cursor..<lineEnd])
                cursor = lineEnd < chunk.endIndex ? chunk.index(after: lineEnd) : chunk.endIndex
                guard !trimmed.isEmpty else { continue }
                if foundHeader == nil {
                    foundHeader = trimmed
                } else {
                    extraLines.append(trimmed)
                }
            }
            guard let h = foundHeader else { return nil }
            header = h
            _ = firstNewline
        } else {
            let trimmed = trimSpaces(chunk)
            guard !trimmed.isEmpty else { return nil }
            header = trimmed
        }

        guard header.first == "[",
              let close = header.firstIndex(of: "]") else { return nil }
        let tsSlice = header[header.index(after: header.startIndex)..<close]
        // Validate timestamp digits & colons without allocating arrays.
        var colonCount = 0
        var segmentDigits = 0
        for byte in tsSlice.utf8 {
            if byte == 0x3A {
                guard segmentDigits > 0 else { return nil }
                colonCount += 1
                segmentDigits = 0
            } else if byte >= 0x30 && byte <= 0x39 {
                segmentDigits += 1
            } else {
                return nil
            }
        }
        guard (1...2).contains(colonCount), segmentDigits > 0 else { return nil }

        var rest = header[header.index(after: close)...]
        guard rest.hasPrefix(" **") else { return nil }
        rest = rest.dropFirst(3)
        guard let labelEnd = rest.range(of: ":**") else { return nil }
        let labelSlice = rest[..<labelEnd.lowerBound]
        let firstText = trimSpaces(rest[labelEnd.upperBound...])

        let text: String
        if extraLines.isEmpty {
            text = String(firstText).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            var parts: [Substring] = [firstText]
            parts.append(contentsOf: extraLines)
            text = parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let label = String(labelSlice)
        var source: String
        var name = label
        if let slash = label.firstIndex(of: "/"),
           label[..<slash] == "Mic" || label[..<slash] == "System" {
            source = String(label[..<slash])
            name = String(label[label.index(after: slash)...])
        } else {
            let plain = unwrapSpeakerLabel(label)
            if let known = channels[plain], known.count == 1, let only = known.first {
                source = only
            } else {
                source = plain == "You" ? "Mic" : "System"
            }
        }
        name = unwrapSpeakerLabel(name)
        guard !name.isEmpty else { return nil }
        let timestamp = String(tsSlice)
        return ParsedTranscriptEntry(
            timestamp: timestamp,
            startSeconds: parseTimestampSeconds(timestamp),
            source: source,
            label: name,
            text: text
        )
    }

    static func fastWordCount(_ text: String) -> Int {
        var count = 0
        var inWord = false
        for byte in text.utf8 {
            if byte >= 0x80 {
                return text.split(whereSeparator: \.isWhitespace).count
            }
            let isSpace = byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0B || byte == 0x0C
            if isSpace {
                inWord = false
            } else if !inWord {
                inWord = true
                count += 1
            }
        }
        return count
    }

    static func parseTimestampSeconds(_ timestamp: String) -> Double {
        // Fast ASCII integer path for "MM:SS" and "H:MM:SS" without allocating arrays.
        // Fall back to Double parsing if any segment exceeds 12 digits so malformed
        // timestamps never overflow Int64.
        var parts = (0, 0, 0)
        var partCount = 0
        var current = 0
        var digitCount = 0
        for byte in timestamp.utf8 {
            if byte == 0x3A { // ':'
                guard digitCount > 0, partCount < 2 else {
                    return parseTimestampSecondsFallback(timestamp)
                }
                if partCount == 0 { parts.0 = current } else { parts.1 = current }
                partCount += 1
                current = 0
                digitCount = 0
            } else if byte >= 0x30 && byte <= 0x39 {
                digitCount += 1
                guard digitCount <= 12 else {
                    return parseTimestampSecondsFallback(timestamp)
                }
                current = current * 10 + Int(byte - 0x30)
            } else {
                return parseTimestampSecondsFallback(timestamp)
            }
        }
        guard digitCount > 0 else {
            return partCount > 0 ? parseTimestampSecondsFallback(timestamp) : 0
        }
        if partCount == 1 {
            return Double(parts.0) * 60 + Double(current)
        } else if partCount == 2 {
            return Double(parts.0) * 3600 + Double(parts.1) * 60 + Double(current)
        }
        return 0
    }

    private static func parseTimestampSecondsFallback(_ timestamp: String) -> Double {
        let components = timestamp.split(separator: ":").compactMap { Double($0) }
        switch components.count {
        case 2:
            return components[0] * 60 + components[1]
        case 3:
            return components[0] * 3600 + components[1] * 60 + components[2]
        default:
            return 0
        }
    }
}
