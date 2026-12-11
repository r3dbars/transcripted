import CryptoKit
import Foundation

/// YAML frontmatter values plus the Markdown body that follows it.
public struct ParsedCaptureDocument {
    public let frontmatter: String
    public let values: [String: String]
    public let body: String
}

/// Parsed meeting transcript. Carries the superset of fields the standalone
/// tools need; each tool maps this into its own output models.
public struct ParsedMeetingCapture {
    public struct Speaker {
        public let id: String
        public let name: String
        public let persistentSpeakerId: String?
        public let confidence: String?
        /// `name_source` frontmatter when present: where a shown but still
        /// unconfirmed name came from (`call_app`: the call app showed this
        /// person talking). Nil for voiceprint, user-given and placeholder names.
        public let nameSource: String?
        public let wordCount: Int
        public let speakingSeconds: Double
    }

    public struct Utterance {
        public let start: Double
        public let end: Double
        public let speakerId: String
        public let text: String
    }

    /// "YYYY-MM-DDTHH:MM:SS" assembled from the frontmatter date and time.
    public let datetime: String
    public let durationSeconds: Int
    public let droppedSegments: Int
    public let sttEngine: String
    /// `diarization_engine` frontmatter: `pyannote_offline`, `nemotron_offline`,
    /// `none`, or any later value, kept as written. `unknown` when absent.
    public let diarizationEngine: String
    /// `voiceprint_model` frontmatter (e.g. `redimnet2-b4`). Absent in files
    /// saved before 2026-09-29 and when no diarizer ran.
    public let voiceprintModel: String?
    /// `format_version` frontmatter when present. Absent means the file predates
    /// capture-format versioning and parses as version 1 (docs/capture-format.md).
    public let formatVersion: Int?
    /// `transcript_style` frontmatter (`raw` or `styled`) when present. Absent
    /// means pre-versioning; the body grammar is sniffed from its heading.
    public let transcriptStyle: String?
    public let speakers: [Speaker]
    public let utterances: [Utterance]
}

/// Shared parser for Transcripted capture Markdown (meeting transcripts,
/// dictation day files, and writing day files). Single source of truth for
/// TranscriptedCLI and TranscriptedMCP.
public enum CaptureMarkdownParser {
    struct ParsedTranscriptEntry {
        let timestamp: String
        let startSeconds: Double
        let source: String
        let label: String
        let text: String
    }

    struct ParsedFrontmatterSpeaker {
        let rawId: String
        let channel: String?
        let name: String
        let persistentSpeakerId: String?
        let confidence: String?
        let nameSource: String?
    }

    // MARK: - Frontmatter

    public static func parseFrontmatter(from content: String) -> ParsedCaptureDocument? {
        guard content.hasPrefix("---\n"),
              let endRange = content.range(
                of: "\n---\n",
                range: content.index(content.startIndex, offsetBy: 4)..<content.endIndex
              ) else {
            return nil
        }

        let frontmatterText = String(content[content.index(content.startIndex, offsetBy: 4)..<endRange.lowerBound])
        var values: [String: String] = [:]
        var currentListKey: String?
        var currentListItems: [String] = []

        func resetList() {
            currentListKey = nil
            currentListItems = []
        }

        func flushList() {
            guard let currentListKey, !currentListItems.isEmpty else { return }
            values[currentListKey] = currentListItems.joined(separator: ", ")
            resetList()
        }

        for line in frontmatterText.components(separatedBy: "\n") {
            let isIndented = line.first?.isWhitespace == true
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }

            if trimmed.hasPrefix("- ") {
                guard currentListKey != nil else { continue }
                currentListItems.append(
                    CaptureMarkdown.unquoteYAMLScalar(String(trimmed.dropFirst(2)))
                )
                continue
            }

            guard !isIndented else { continue }

            flushList()

            guard let separator = trimmed.firstIndex(of: ":") else {
                continue
            }

            let key = String(trimmed[..<separator]).trimmingCharacters(in: .whitespaces)
            let value = CaptureMarkdown.unquoteYAMLScalar(String(trimmed[trimmed.index(after: separator)...]))

            if value.isEmpty {
                currentListKey = key
                currentListItems = []
                continue
            }

            if value.hasPrefix("["), value.hasSuffix("]") {
                let inner = String(value.dropFirst().dropLast())
                values[key] = inner
                    .components(separatedBy: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: ", ")
                resetList()
                continue
            }

            values[key] = value
            resetList()
        }
        flushList()

        return ParsedCaptureDocument(
            frontmatter: frontmatterText,
            values: values,
            body: String(content[endRange.upperBound...])
        )
    }

    // MARK: - Meetings

    /// `metadataSidecar` holds the values a `format_version: 2` restyle moved
    /// out of the Markdown (`CaptureMeetingMetadataSidecar`); a key in the
    /// frontmatter always wins over it.
    public static func parseMeeting(
        from content: String,
        metadataSidecar: [String: String] = [:]
    ) -> ParsedMeetingCapture? {
        guard let document = parseFrontmatter(from: content) else { return nil }
        return parseMeeting(document: document, metadataSidecar: metadataSidecar)
    }

    /// Parses a meeting transcript from an already-split frontmatter document
    /// without re-parsing frontmatter.
    public static func parseMeeting(
        document: ParsedCaptureDocument,
        metadataSidecar: [String: String] = [:]
    ) -> ParsedMeetingCapture {
        let speakerMetadata = parseFrontmatterSpeakers(fromFrontmatter: document.frontmatter)
        let entries = parseTranscriptEntries(
            from: document.body,
            dialogueChannels: dialogueChannelsByName(speakerMetadata)
        )
        let micSpeakerMetadataByName = uniqueSpeakerMetadataByNormalizedName(
            speakerMetadata,
            channel: "mic",
            includeChannelless: false
        )
        let systemSpeakerMetadataByName = uniqueSpeakerMetadataByNormalizedName(
            speakerMetadata,
            channel: "system",
            includeChannelless: true
        )
        let speakerMetadataByScopedId = scopedSpeakerMetadataById(speakerMetadata)
        let reservedSpeakerIds = Set(speakerMetadata.compactMap(reservedSpeakerId))

        var generatedIDsByLabel: [String: String] = [:]
        var assignedSpeakerIds = reservedSpeakerIds
        var nextMicId = 0
        var nextSystemId = 0
        var utterances: [ParsedMeetingCapture.Utterance] = []
        utterances.reserveCapacity(entries.count)

        for index in entries.indices {
            let entry = entries[index]
            let normalizedLabel = normalizeSpeakerLabel(entry.label)
            let speakerId: String

            if entry.source == "Mic" {
                if let metadata = micSpeakerMetadataByName[normalizedLabel] {
                    speakerId = "mic_\(metadata.rawId)"
                } else if let existing = generatedIDsByLabel["mic:\(normalizedLabel)"] {
                    speakerId = existing
                } else {
                    while assignedSpeakerIds.contains("mic_\(nextMicId)") {
                        nextMicId += 1
                    }
                    speakerId = "mic_\(nextMicId)"
                    generatedIDsByLabel["mic:\(normalizedLabel)"] = speakerId
                    nextMicId += 1
                }
            } else if let metadata = systemSpeakerMetadataByName[normalizedLabel] {
                speakerId = "system_\(metadata.rawId)"
            } else if let existing = generatedIDsByLabel["system:\(normalizedLabel)"] {
                speakerId = existing
            } else {
                while assignedSpeakerIds.contains("system_\(nextSystemId)") {
                    nextSystemId += 1
                }
                speakerId = "system_\(nextSystemId)"
                generatedIDsByLabel["system:\(normalizedLabel)"] = speakerId
                nextSystemId += 1
            }
            assignedSpeakerIds.insert(speakerId)

            let nextEntry = index + 1 < entries.count ? entries[index + 1] : nil
            utterances.append(ParsedMeetingCapture.Utterance(
                start: entry.startSeconds,
                end: estimatedEndSeconds(for: entry, next: nextEntry),
                speakerId: speakerId,
                text: entry.text
            ))
        }

        let grouped = Dictionary(grouping: zip(entries, utterances), by: { $0.1.speakerId })
        let speakers = grouped.keys.sorted().map { speakerId -> ParsedMeetingCapture.Speaker in
            let groupedUtterances = grouped[speakerId] ?? []
            let displayName = groupedUtterances.first?.0.label ?? speakerId
            let normalizedDisplayName = normalizeSpeakerLabel(displayName)
            let metadata: ParsedFrontmatterSpeaker?
            if let exactMetadata = speakerMetadataByScopedId[speakerId] {
                metadata = exactMetadata
            } else if speakerId.hasPrefix("mic_") {
                metadata = micSpeakerMetadataByName[normalizedDisplayName]
            } else if speakerId.hasPrefix("system_") {
                metadata = systemSpeakerMetadataByName[normalizedDisplayName]
            } else {
                metadata = nil
            }
            let wordCount = groupedUtterances.reduce(0) { $0 + Self.fastWordCount($1.0.text) }
            let speakingSeconds = groupedUtterances.reduce(0.0) { $0 + max(0, $1.1.end - $1.1.start) }
            return ParsedMeetingCapture.Speaker(
                id: speakerId,
                name: displayName,
                persistentSpeakerId: metadata?.persistentSpeakerId,
                confidence: metadata?.confidence,
                nameSource: metadata?.nameSource,
                wordCount: wordCount,
                speakingSeconds: (speakingSeconds * 10).rounded() / 10
            )
        }

        let values = metadataSidecar.merging(document.values) { _, frontmatter in frontmatter }
        return ParsedMeetingCapture(
            datetime: localDateTime(values),
            durationSeconds: parseDurationSeconds(values["duration"]),
            droppedSegments: Int(values["dropped_segments"] ?? "") ?? 0,
            sttEngine: values["transcription_engine"] ?? "unknown",
            diarizationEngine: values["diarization_engine"] ?? "unknown",
            voiceprintModel: values["voiceprint_model"].flatMap { $0.isEmpty ? nil : $0 },
            formatVersion: Int(document.values["format_version"] ?? ""),
            transcriptStyle: document.values["transcript_style"],
            speakers: speakers,
            utterances: utterances
        )
    }

    // MARK: - Dictation days

    public static func parseDictationDay(from content: String, markdownURL url: URL) -> ParsedDictationDayCapture? {
        guard let document = parseFrontmatter(from: content) else { return nil }

        let entries = parseDictationEntries(from: document.body, filename: url.lastPathComponent)
        let fallbackDate = url.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "Dictations_", with: "")

        return ParsedDictationDayCapture(
            captureType: document.values["capture_type"] ?? "dictation_day",
            date: document.values["date"] ?? fallbackDate,
            formatVersion: Int(document.values["format_version"] ?? ""),
            markdownFilename: url.lastPathComponent,
            entryCount: entries.count,
            wordCount: entries.reduce(0) { $0 + $1.wordCount },
            entries: entries
        )
    }

    // MARK: - Writing days

    /// Parse a writing day file. Unknown frontmatter keys and unknown metadata
    /// lines inside an entry are ignored; a missing `Bundle ID:` line yields a
    /// nil bundle ID.
    public static func parseWritingDay(from content: String, markdownURL url: URL) -> ParsedWritingDayCapture? {
        guard let document = parseFrontmatter(from: content) else { return nil }

        let entries = parseWritingEntries(from: document.body, filename: url.lastPathComponent)
        let fallbackDate = url.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: CaptureMarkdown.writingDayFilenamePrefix, with: "")

        return ParsedWritingDayCapture(
            captureType: document.values["capture_type"] ?? CaptureMarkdownKind.writingDay.rawValue,
            date: document.values["date"] ?? fallbackDate,
            formatVersion: Int(document.values["format_version"] ?? ""),
            markdownFilename: url.lastPathComponent,
            entryCount: entries.count,
            wordCount: entries.reduce(0) { $0 + $1.wordCount },
            acceptedWordCount: entries.reduce(0) { $0 + $1.acceptedWordCount },
            entries: entries
        )
    }

    // MARK: - Frontmatter speakers

    private static func parseFrontmatterSpeakers(fromFrontmatter frontmatter: String) -> [ParsedFrontmatterSpeaker] {
        let speakerLines: [String]
        if frontmatter.hasPrefix("speakers:\n") {
            speakerLines = String(frontmatter.dropFirst("speakers:\n".count)).components(separatedBy: "\n")
        } else if let sectionRange = frontmatter.range(of: "\nspeakers:\n") {
            speakerLines = String(frontmatter[sectionRange.upperBound...]).components(separatedBy: "\n")
        } else {
            return []
        }

        var speakers: [ParsedFrontmatterSpeaker] = []
        var currentId: String?
        var currentChannel: String?
        var currentName: String?
        var currentPersistentSpeakerId: String?
        var currentConfidence: String?
        var currentNameSource: String?

        func flush() {
            if let currentId, let currentName {
                speakers.append(ParsedFrontmatterSpeaker(
                    rawId: currentId,
                    channel: currentChannel,
                    name: currentName,
                    persistentSpeakerId: currentPersistentSpeakerId,
                    confidence: currentConfidence,
                    nameSource: currentNameSource
                ))
            }
            currentId = nil
            currentChannel = nil
            currentName = nil
            currentPersistentSpeakerId = nil
            currentConfidence = nil
            currentNameSource = nil
        }

        for rawLine in speakerLines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("- id:") {
                flush()
                currentId = CaptureMarkdown.unquoteYAMLScalar(String(trimmed.dropFirst(5)))
            } else if trimmed.hasPrefix("channel:") {
                currentChannel = CaptureMarkdown.unquoteYAMLScalar(String(trimmed.dropFirst(8)))
                    .lowercased()
            } else if trimmed.hasPrefix("name:") {
                currentName = CaptureMarkdown.unquoteYAMLScalar(String(trimmed.dropFirst(5)))
            } else if trimmed.hasPrefix("db_id:") {
                currentPersistentSpeakerId = CaptureMarkdown.unquoteYAMLScalar(String(trimmed.dropFirst(6)))
            } else if trimmed.hasPrefix("name_source:") {
                currentNameSource = CaptureMarkdown.unquoteYAMLScalar(String(trimmed.dropFirst(12)))
            } else if trimmed.hasPrefix("confidence:") {
                currentConfidence = CaptureMarkdown.unquoteYAMLScalar(String(trimmed.dropFirst(11)))
            } else if !trimmed.isEmpty, !trimmed.hasPrefix("-"),
                      !(rawLine.first?.isWhitespace ?? false) {
                // Only a new top-level frontmatter key ends the speakers block.
                // Indented keys the parser doesn't model (channel:, source:,
                // future writer fields) belong to the current entry and are
                // skipped, not treated as terminators.
                break
            }
        }
        flush()

        return speakers
    }

    private static func uniqueSpeakerMetadataByNormalizedName(
        _ speakers: [ParsedFrontmatterSpeaker],
        channel: String,
        includeChannelless: Bool
    ) -> [String: ParsedFrontmatterSpeaker] {
        var grouped: [String: [ParsedFrontmatterSpeaker]] = [:]
        for speaker in speakers where speaker.channel == channel || (includeChannelless && speaker.channel == nil) {
            grouped[normalizeSpeakerLabel(speaker.name), default: []].append(speaker)
        }

        var unique: [String: ParsedFrontmatterSpeaker] = [:]
        for (name, matches) in grouped where matches.count == 1 {
            unique[name] = matches[0]
        }
        return unique
    }

    private static func scopedSpeakerMetadataById(
        _ speakers: [ParsedFrontmatterSpeaker]
    ) -> [String: ParsedFrontmatterSpeaker] {
        var metadata: [String: ParsedFrontmatterSpeaker] = [:]
        for speaker in speakers {
            guard let speakerId = reservedSpeakerId(for: speaker),
                  metadata[speakerId] == nil
            else { continue }
            metadata[speakerId] = speaker
        }
        return metadata
    }

    private static func reservedSpeakerId(for speaker: ParsedFrontmatterSpeaker) -> String? {
        if let metadataChannel = speaker.channel {
            guard metadataChannel == "mic" || metadataChannel == "system" else { return nil }
            return "\(metadataChannel)_\(speaker.rawId)"
        }
        return "system_\(speaker.rawId)"
    }

    // MARK: - Transcript entries

    private static func parseTranscriptEntries(
        from body: String,
        dialogueChannels: [String: Set<String>]
    ) -> [ParsedTranscriptEntry] {
        if let range = body.range(of: "## Transcript\n\n") {
            let transcriptBody = body[range.upperBound...]
            var entries: [ParsedTranscriptEntry] = []
            var cursor = transcriptBody.startIndex
            let end = transcriptBody.endIndex
            while cursor < end {
                let nextBreak = transcriptBody.range(of: "\n\n", range: cursor..<end)
                let chunkEnd = nextBreak?.lowerBound ?? end
                let chunk = transcriptBody[cursor..<chunkEnd]
                cursor = nextBreak?.upperBound ?? end
                if chunk.contains(where: { !$0.isWhitespace }) {
                    if let parsed = parseDialogueTranscriptEntry(chunk, channels: dialogueChannels)
                        ?? parseStyledTranscriptEntry(String(chunk)) {
                        entries.append(parsed)
                    }
                }
            }
            if !entries.isEmpty { return entries }
        }

        if let range = body.range(of: "## Full Transcript\n\n") {
            let transcriptBody = body[range.upperBound...]
            return transcriptBody.split(separator: "\n", omittingEmptySubsequences: false).compactMap {
                parseLegacyTranscriptLine(String($0))
            }
        }

        return body.split(separator: "\n", omittingEmptySubsequences: false).compactMap {
            parseLegacyTranscriptLine(String($0))
        }
    }

    private static func parseLegacyTranscriptLine(_ line: String) -> ParsedTranscriptEntry? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("["),
              let timestampEnd = trimmed.firstIndex(of: "]") else { return nil }
        let timestamp = String(trimmed[trimmed.index(after: trimmed.startIndex)..<timestampEnd])
        let afterTimestamp = trimmed[trimmed.index(after: timestampEnd)...]
        guard afterTimestamp.hasPrefix(" ["),
              let sourceStart = trimmed.index(timestampEnd, offsetBy: 3, limitedBy: trimmed.endIndex) else { return nil }
        guard let labelEnd = trimmed.range(of: "] ", range: sourceStart..<trimmed.endIndex) else { return nil }
        let sourceLabel = trimmed[sourceStart..<labelEnd.lowerBound]
        guard let separator = sourceLabel.firstIndex(of: "/") else { return nil }

        let source = String(sourceLabel[..<separator])
        let label = unwrapSpeakerLabel(String(sourceLabel[sourceLabel.index(after: separator)...]))
        return ParsedTranscriptEntry(
            timestamp: timestamp,
            startSeconds: parseTimestampSeconds(timestamp),
            source: source,
            label: label,
            text: String(trimmed[labelEnd.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    private static let styledHeaderRegex = try? NSRegularExpression(pattern: #"^([0-9:]+)\s+\[(.+?)\]$"#)

    private static func parseStyledTranscriptEntry(_ chunk: String) -> ParsedTranscriptEntry? {
        let lines = chunk.components(separatedBy: "\n").filter { !$0.isEmpty }
        guard let header = lines.first else { return nil }
        let normalizedHeader = header
            .replacingOccurrences(of: "**", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let regex = styledHeaderRegex else { return nil }
        let nsHeader = normalizedHeader as NSString
        let range = NSRange(location: 0, length: nsHeader.length)
        guard let match = regex.firstMatch(in: normalizedHeader, range: range),
              match.numberOfRanges >= 3 else { return nil }
        let timestamp = nsHeader.substring(with: match.range(at: 1))
        let sourceLabel = nsHeader.substring(with: match.range(at: 2))
        guard let separator = sourceLabel.firstIndex(of: "/") else { return nil }

        let source = String(sourceLabel[..<separator])
        let label = unwrapSpeakerLabel(String(sourceLabel[sourceLabel.index(after: separator)...]))
        return ParsedTranscriptEntry(
            timestamp: timestamp,
            startSeconds: parseTimestampSeconds(timestamp),
            source: source,
            label: label,
            text: lines.dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    // MARK: - Day-file entries (dictation + writing)

    /// Which day-file grammar a section belongs to. Each flavor recognizes only
    /// the metadata lines its writer emits, so a line one kind doesn't know
    /// (a dictation `Accepted words:`, a writing `Delivery:`) behaves exactly as
    /// any other unknown line: dropped once metadata has started, body text
    /// before that.
    private enum DayFileFlavor {
        case dictation
        case writing

        var recognizesDelivery: Bool { self == .dictation }
        var recognizesLegacyTimestamp: Bool { self == .dictation }
        var recognizesAcceptedWords: Bool { self == .writing }
        var recognizesAudio: Bool { self == .dictation }
    }

    /// One `## ` section of a day file, before per-kind defaults are applied.
    private struct DayFileSection {
        let heading: String
        let title: String
        var entryId = ""
        var legacyIdentity = ""
        var createdAt = ""
        var sourceAppName: String?
        var sourceAppBundleId: String?
        var delivery: String?
        var wordCount = 0
        var characterCount = 0
        var acceptedWordCount = 0
        var audioRelativePath: String?
        var text = ""

        /// The heading without its `## ` marker, used when the title is empty.
        var headingText: String {
            heading.replacingOccurrences(of: "## ", with: "")
        }
    }

    // Dictation writes raw body text, so ordinary Markdown headings are not
    // entry separators. Match the app's timestamped heading grammar instead.
    private static let dictationEntryHeadingRegex = try? NSRegularExpression(
        pattern: #"^## \d{1,2}:\d{2} [AP]M - .+"#
    )

    private static func isDayEntryHeading(_ line: String, flavor: DayFileFlavor) -> Bool {
        guard line.hasPrefix("## ") else { return false }
        switch flavor {
        case .writing: return true // Writing escapes heading-shaped body lines.
        case .dictation:
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            return dictationEntryHeadingRegex?.firstMatch(in: line, range: range) != nil
        }
    }

    private static func parseDayFileSections(from body: String, flavor: DayFileFlavor, filename: String) -> [DayFileSection] {
        let lines = body.components(separatedBy: "\n")
        var sections: [String] = []
        var currentSection: [String] = []

        for line in lines {
            if isDayEntryHeading(line, flavor: flavor) {
                if !currentSection.isEmpty {
                    sections.append(currentSection.joined(separator: "\n"))
                }
                currentSection = [line]
            } else if !currentSection.isEmpty {
                currentSection.append(line)
            }
        }

        if !currentSection.isEmpty {
            sections.append(currentSection.joined(separator: "\n"))
        }

        var occurrences: [String: Int] = [:]
        return sections.compactMap { section -> DayFileSection? in
            let lines = section.components(separatedBy: "\n")
            guard let heading = lines.first, heading.hasPrefix("## ") else { return nil }
            let title = heading.replacingOccurrences(of: "## ", with: "")
                .components(separatedBy: " - ")
                .dropFirst()
                .joined(separator: " - ")

            var parsed = DayFileSection(heading: heading, title: title)
            var bodyLines: [String] = []
            var inBody = false
            var sawMetadata = false

            func value(of line: String, key: String) -> String {
                line.replacingOccurrences(of: key, with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }

            for line in lines.dropFirst() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    if !inBody, sawMetadata {
                        inBody = true
                    } else if inBody {
                        bodyLines.append("")
                    }
                    continue
                }

                if inBody {
                    bodyLines.append(line)
                    continue
                }

                if trimmed.hasPrefix("Entry ID:") {
                    sawMetadata = true
                    parsed.entryId = value(of: trimmed, key: "Entry ID:")
                        .trimmingCharacters(in: CharacterSet(charactersIn: "`"))
                } else if trimmed.hasPrefix("Captured:") {
                    sawMetadata = true
                    parsed.createdAt = value(of: trimmed, key: "Captured:")
                } else if trimmed.hasPrefix("Source app:") {
                    sawMetadata = true
                    parsed.sourceAppName = value(of: trimmed, key: "Source app:")
                } else if trimmed.hasPrefix("Bundle ID:") {
                    sawMetadata = true
                    parsed.sourceAppBundleId = value(of: trimmed, key: "Bundle ID:")
                        .trimmingCharacters(in: CharacterSet(charactersIn: "`"))
                } else if flavor.recognizesDelivery, trimmed.hasPrefix("Delivery:") {
                    sawMetadata = true
                    parsed.delivery = value(of: trimmed, key: "Delivery:")
                } else if trimmed.hasPrefix("Words:") {
                    sawMetadata = true
                    parsed.wordCount = Int(value(of: trimmed, key: "Words:")) ?? 0
                } else if trimmed.hasPrefix("Characters:") {
                    sawMetadata = true
                    parsed.characterCount = Int(value(of: trimmed, key: "Characters:")) ?? 0
                } else if flavor.recognizesAcceptedWords, trimmed.hasPrefix("Accepted words:") {
                    sawMetadata = true
                    parsed.acceptedWordCount = Int(value(of: trimmed, key: "Accepted words:")) ?? 0
                } else if flavor.recognizesAudio, trimmed.hasPrefix("Audio:") {
                    sawMetadata = true
                    let audio = value(of: trimmed, key: "Audio:")
                        .trimmingCharacters(in: CharacterSet(charactersIn: "`"))
                    parsed.audioRelativePath = audio.isEmpty ? nil : audio
                } else if flavor.recognizesLegacyTimestamp, trimmed.hasPrefix("Timestamp:") {
                    sawMetadata = true
                    // Backward compatibility with pre-refactor dictation markdown.
                    parsed.createdAt = value(of: trimmed, key: "Timestamp:")
                } else if !sawMetadata {
                    inBody = true
                    bodyLines.append(line)
                }
            }

            parsed.text = bodyLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if parsed.entryId.isEmpty {
                let digest = legacyDigest(filename: filename, section: section)
                let occurrence = occurrences[digest, default: 0]
                occurrences[digest] = occurrence + 1
                parsed.legacyIdentity = "\(digest)-\(occurrence)"
            }
            return parsed
        }
    }

    /// Deterministic identity for old day-file sections without an Entry ID.
    /// Length-prefix components to keep their boundaries unambiguous. IDs are
    /// scoped to the filename, so moving a library does not change them.
    private static func legacyDigest(filename: String, section: String) -> String {
        let components = [filename, section.trimmingCharacters(in: .whitespacesAndNewlines)]
        let payload = components.map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(payload.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Dictation entries

    private static func parseDictationEntries(from body: String, filename: String) -> [ParsedDictationDayCapture.Entry] {
        parseDayFileSections(from: body, flavor: .dictation, filename: filename).map { section in
            ParsedDictationDayCapture.Entry(
                id: section.entryId.isEmpty ? "dictation-legacy-\(section.legacyIdentity)" : section.entryId,
                createdAt: section.createdAt.isEmpty ? "1970-01-01T00:00:00Z" : section.createdAt,
                title: section.title.isEmpty ? section.headingText : section.title,
                text: section.text,
                sourceAppName: section.sourceAppName ?? "Unknown",
                sourceAppBundleId: section.sourceAppBundleId,
                delivery: section.delivery ?? "failed",
                wordCount: section.wordCount == 0 ? section.text.split(whereSeparator: \.isWhitespace).count : section.wordCount,
                characterCount: section.characterCount == 0 ? section.text.count : section.characterCount,
                audioRelativePath: section.audioRelativePath
            )
        }
        .sorted { $0.createdAt < $1.createdAt }
    }

    // MARK: - Writing entries

    /// The app's `WritingDayFileFormatter` writes a body line that starts with
    /// `## ` as `\## ` so it can't open a new section. Undo that on read.
    static func unescapeWritingBody(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.hasPrefix("\\## ") ? String($0.dropFirst()) : String($0) }
            .joined(separator: "\n")
    }

    private static func parseWritingEntries(from body: String, filename: String) -> [ParsedWritingDayCapture.Entry] {
        parseDayFileSections(from: body, flavor: .writing, filename: filename).map { section in
            let text = unescapeWritingBody(section.text)
            return ParsedWritingDayCapture.Entry(
                id: section.entryId.isEmpty ? "writing-legacy-\(section.legacyIdentity)" : section.entryId,
                createdAt: section.createdAt.isEmpty ? "1970-01-01T00:00:00Z" : section.createdAt,
                title: section.title.isEmpty ? section.headingText : section.title,
                text: text,
                sourceAppName: section.sourceAppName ?? "Unknown",
                sourceAppBundleId: section.sourceAppBundleId,
                wordCount: section.wordCount == 0 ? text.split(whereSeparator: \.isWhitespace).count : section.wordCount,
                characterCount: section.characterCount == 0 ? text.count : section.characterCount,
                acceptedWordCount: max(0, section.acceptedWordCount)
            )
        }
        .sorted { $0.createdAt < $1.createdAt }
    }

    // MARK: - Shared scalar parsing

    private static func estimatedEndSeconds(for entry: ParsedTranscriptEntry, next: ParsedTranscriptEntry?) -> Double {
        if let next, next.startSeconds > entry.startSeconds {
            return next.startSeconds
        }
        let estimatedDuration = max(1.0, min(20.0, Double(fastWordCount(entry.text)) / 2.5))
        return entry.startSeconds + estimatedDuration
    }

    /// Upper bound for a single `duration:` component, chosen so the largest
    /// possible `h*3600 + m*60 + s` stays trivially inside `Int`.
    private static let maxDurationComponent = 1_000_000

    private static func parseDurationSeconds(_ rawDuration: String?) -> Int {
        guard let rawDuration else { return 0 }
        let rawComponents = rawDuration.split(separator: ":", omittingEmptySubsequences: false)
        let components = rawComponents.compactMap { Int($0) }
        // Components are only implicitly bounded above by `Int()` parsing, so a
        // hand-edited or corrupted `duration:` like "200000000000000000:00"
        // would overflow the *60 / *3600 multiply below — a trap that takes
        // down transcripted-mcp during startup reconcile, or transcripted-cli
        // on any context command. A day is 86,400s; anything past this ceiling
        // is not a real recording length.
        guard components.count == rawComponents.count,
              !components.contains(where: { $0 < 0 || $0 > maxDurationComponent }) else {
            return 0
        }
        switch components.count {
        case 1:
            return components[0]
        case 2:
            return components[0] * 60 + components[1]
        case 3:
            return components[0] * 3600 + components[1] * 60 + components[2]
        default:
            return 0
        }
    }

    static func unwrapSpeakerLabel(_ label: String) -> String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[["), trimmed.hasSuffix("]]") {
            return String(trimmed.dropFirst(2).dropLast(2))
        }
        return trimmed
    }

    private static func normalizeSpeakerLabel(_ label: String) -> String {
        unwrapSpeakerLabel(label).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
