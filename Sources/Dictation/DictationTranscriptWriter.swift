// DictationTranscriptWriter.swift
// Persists completed dictations as markdown artifacts for later agent/context use.

import AppKit
import Darwin
import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

struct SavedDictationTranscript: Sendable {
    let url: URL
    let title: String
}

enum DictationDelivery: String, Sendable {
    case pasted
    case copied
    case failed
    /// The session was finalized and saved without pasting into the focused app
    /// — used when the 15-minute session cap recovers a walked-away dictation.
    case savedWithoutPaste = "saved_without_paste"

    var summaryText: String {
        switch self {
        case .pasted: return "Pasted"
        case .copied: return "Copied to clipboard"
        case .failed: return "Saved only"
        case .savedWithoutPaste: return "Saved only"
        }
    }
}

enum DictationTranscriptMutationLock {
    private static let writeLock = NSLock()

    static func withLock<T>(_ operation: () throws -> T) rethrows -> T {
        writeLock.lock()
        defer { writeLock.unlock() }
        return try operation()
    }
}

enum DictationTranscriptWriter {
    private static let entryIdFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return formatter
    }()

    private static let sectionTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "h:mm a"
        return formatter
    }()

    private static let dayTitleFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale.current
        formatter.dateStyle = .long
        formatter.timeStyle = .none
        return formatter
    }()

    private static let fallbackTitleFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale.current
        formatter.dateFormat = "MMM d 'at' h:mm a"
        return formatter
    }()

    @discardableResult
    static func save(
        text: String,
        sourceApp: NSRunningApplication?,
        delivery: DictationDelivery,
        createdAt: Date = Date(),
        directory: URL? = nil,
        audioRelativePath: String? = nil
    ) throws -> SavedDictationTranscript {
        try save(
            text: text,
            sourceAppName: sourceApp?.localizedName ?? "Unknown",
            sourceBundleID: sourceApp?.bundleIdentifier,
            delivery: delivery,
            createdAt: createdAt,
            directory: directory,
            audioRelativePath: audioRelativePath
        )
    }

    @discardableResult
    static func save(
        text: String,
        sourceAppName: String,
        sourceBundleID: String?,
        delivery: DictationDelivery,
        createdAt: Date = Date(),
        directory: URL? = nil,
        audioRelativePath: String? = nil
    ) throws -> SavedDictationTranscript {
        try DictationTranscriptMutationLock.withLock {
            try saveLocked(
                text: text,
                sourceAppName: sourceAppName,
                sourceBundleID: sourceBundleID,
                delivery: delivery,
                createdAt: createdAt,
                directory: directory,
                audioRelativePath: audioRelativePath
            )
        }
    }

    private static func saveLocked(
        text: String,
        sourceAppName: String,
        sourceBundleID: String?,
        delivery: DictationDelivery,
        createdAt: Date,
        directory: URL?,
        audioRelativePath: String?
    ) throws -> SavedDictationTranscript {
        let normalizedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = buildTitle(from: normalizedText, createdAt: createdAt)
        let folder = directory ?? DictationStoragePaths.transcriptsFolder
        if directory != nil {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let url = dailyFileURL(for: createdAt, in: folder)

        let sourceBundleID = sourceBundleID ?? ""
        let wordCount = normalizedText.split(whereSeparator: \.isWhitespace).count
        let characterCount = normalizedText.count
        let entryID = "dictation-\(entryIdFormatter.string(from: createdAt))-\(UUID().uuidString.lowercased())"
        let dayHeader = dailyHeader(for: createdAt)
        let section = dailySection(
            entryID: entryID,
            title: title,
            text: normalizedText,
            createdAt: createdAt,
            sourceAppName: sourceAppName,
            sourceBundleID: sourceBundleID,
            delivery: delivery,
            wordCount: wordCount,
            characterCount: characterCount,
            audioRelativePath: audioRelativePath
        )

        try appendSection(section, dayHeader: dayHeader, to: url)

        FileManager.default.restrictFileToOwnerOnly(at: url)

        return SavedDictationTranscript(url: url, title: title)
    }

    static func dailyFileURL(for date: Date, in directory: URL) -> URL {
        let slug = DateFormattingHelper.formatDayStamp(date)
        return directory.appendingPathComponent("Dictations_\(slug).md", isDirectory: false)
    }

    private static func dailyHeader(for date: Date) -> String {
        let escapedTitle = "Dictations for \(dayTitleFormatter.string(from: date))"
            .replacingOccurrences(of: "\"", with: "'")

        // `format_version: 1` is the capture-format contract from
        // docs/capture-format.md — absent means the day file predates
        // versioning and parses the same way. Keep frontmatter keys flat.
        return """
        ---
        title: "\(escapedTitle)"
        date: \(DateFormattingHelper.formatDayStamp(date))
        capture_type: dictation_day
        format_version: 1
        ---

        # Dictations for \(dayTitleFormatter.string(from: date))
        """
    }

    private static func dailySection(
        entryID: String,
        title: String,
        text: String,
        createdAt: Date,
        sourceAppName: String,
        sourceBundleID: String,
        delivery: DictationDelivery,
        wordCount: Int,
        characterCount: Int,
        audioRelativePath: String?
    ) -> String {
        let headingTitle = title.replacingOccurrences(of: "\n", with: " ")
        let bundleLine = sourceBundleID.isEmpty ? "" : "\nBundle ID: `\(sourceBundleID)`"
        // Relative to the dictations folder; the file may age out later.
        let audioLine = audioRelativePath.map { "\nAudio: `\($0)`" } ?? ""

        return """
        ## \(sectionTimeFormatter.string(from: createdAt)) - \(headingTitle)

        Entry ID: `\(entryID)`
        Captured: \(DateFormattingHelper.formatISO8601WithFractionalSeconds(createdAt))
        Source app: \(sourceAppName)\(bundleLine)
        Delivery: \(delivery.rawValue)
        Words: \(wordCount)
        Characters: \(characterCount)\(audioLine)

        \(text)
        """
    }

    /// Only a missing file permits creation. A failed lookup on an offline
    /// library must never turn an existing day into a one-entry replacement.
    private static func appendSection(_ section: String, dayHeader: String, to url: URL) throws {
        var data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            // Stage beside the destination so publishing is atomic. If a sync
            // client created the day meanwhile, read and extend its version.
            let staged = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
            let body = Data((dayHeader + "\n\n" + section).utf8)
            try body.write(to: staged, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: staged) }
            FileManager.default.restrictFileToOwnerOnly(at: staged)
            if renamex_np(staged.path, url.path, UInt32(RENAME_EXCL)) == 0 { return }
            let code = errno
            if code == ENOTSUP || code == EOPNOTSUPP {
                // Some external volumes lack exclusive rename. Never fall back
                // to an unconditional replacement, even on those volumes.
                do {
                    try body.write(to: url, options: .withoutOverwriting)
                    return
                } catch CocoaError.fileWriteFileExists {
                    // A concurrent creator won. Append to its file below.
                }
            } else if code != EEXIST {
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            data = try Data(contentsOf: url)
        }

        if data.isEmpty { data = Data(dayHeader.utf8) }
        if !data.suffix(2).elementsEqual([0x0A, 0x0A]) { data.append(contentsOf: [0x0A, 0x0A]) }
        data.append(contentsOf: section.utf8)
        try TranscriptFileRewrite.write(data, to: url)
    }

    /// The heading title for a section: the first seven words, or a dated
    /// fallback for very short text. `DictationEntryTextRewrite` reuses it.
    static func buildTitle(from text: String, createdAt: Date) -> String {
        let words = text
            .replacingOccurrences(of: "\n", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .prefix(7)
            .map(String.init)

        let candidate = words.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if candidate.count >= 10 {
            return candidate
        }

        return "Dictation \(fallbackTitleFormatter.string(from: createdAt))"
    }
}
