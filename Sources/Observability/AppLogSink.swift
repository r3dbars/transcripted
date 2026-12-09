// AppLogSink.swift
// Shared logging service — tracks every user action with timestamps.
// Writes debug.log in the app-owned logs folder.
//
// See docs/observability.md for how this fits alongside TranscriptedCore's
// AppLogger, FileLogger, EventReporter, and ReliabilityPacketRecorder.

import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

private actor AppLogSinkFileWriter {
    private var logPath: String?
    private var handle: FileHandle?
    /// Live byte count for the open log. `reset(at:)` seeds it from the file on
    /// disk and `append(_:)` keeps it current, so a resident menubar app trims
    /// mid-session instead of only at launch.
    private var trackedByteCount: UInt64 = 0

    func reset(at path: String) {
        logPath = path
        closeHandle()

        let fm = FileManager.default
        try? fm.createPrivateDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent())
        if fm.fileExists(atPath: path) {
            do {
                let attrs = try fm.attributesOfItem(atPath: path)
                if let size = attrs[.size] as? UInt64, size > TranscriptedConstants.logRotationThreshold {
                    // Trigger (byte size, checked here at session start and again
                    // after each append) stays local; the actual read/trim/rewrite
                    // mechanics are shared with TranscriptedCore's FileLogger via
                    // LogTailTrimmer.
                    LogTailTrimmer.trimIfNeeded(
                        at: path,
                        maxLines: nil,
                        keepLines: TranscriptedConstants.logRotationKeepLines,
                        filterEmptyLines: false,
                        appendsTrailingNewline: false
                    )
                }
            } catch {
                fputs("⚠️ LOGGER | failed to read log file attributes: \(error.localizedDescription)\n", stderr)
            }
            // File exists and is either small enough or just rotated — open for append
        } else {
            fm.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
        }

        fm.restrictFileToOwnerOnly(at: URL(fileURLWithPath: path))

        trackedByteCount = Self.fileByteCount(at: path)
        openHandleIfNeeded()
    }

    func append(_ line: String) {
        guard !line.isEmpty else { return }
        openHandleIfNeeded()
        guard let data = line.data(using: .utf8), let handle else { return }
        LockedFileAppender.append(data, to: handle)
        trackedByteCount += UInt64(data.count)
        trimIfGrownPastThreshold()
    }

    /// Same trigger and mechanics as `reset(at:)`, re-checked as the file grows.
    /// The handle has to close first: LogTailTrimmer rewrites the file, so an
    /// open append handle would keep seeking past the trimmed end.
    private func trimIfGrownPastThreshold() {
        guard let logPath,
              trackedByteCount > TranscriptedConstants.logRotationThreshold else { return }

        closeHandle()
        LogTailTrimmer.trimIfNeeded(
            at: logPath,
            maxLines: nil,
            keepLines: TranscriptedConstants.logRotationKeepLines,
            filterEmptyLines: false,
            appendsTrailingNewline: false
        )
        trackedByteCount = Self.fileByteCount(at: logPath)
        openHandleIfNeeded()
    }

    private static func fileByteCount(at path: String) -> UInt64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? UInt64 else { return 0 }
        return size
    }

    private func openHandleIfNeeded() {
        guard handle == nil, let path = logPath else { return }
        handle = FileHandle(forWritingAtPath: path)
        // seekToEnd() (error-returning) instead of the legacy seekToEndOfFile(),
        // which raises an uncatchable ObjC NSException on failure and hard-crashes.
        do {
            try handle?.seekToEnd()
        } catch {
            fputs("⚠️ LOGGER | failed to seek debug log: \(ObservabilityTextRedactor.redact(error.localizedDescription))\n", stderr)
        }
    }

    private func closeHandle() {
        try? handle?.close()
        handle = nil
    }

    deinit {
        try? handle?.close()
    }
}

@MainActor
class AppLogSink {
    private let logFilePath: String
    private let fileWriter = AppLogSinkFileWriter()
    private var pendingWrite: Task<Void, Never>?

    private nonisolated static let timestampFormatterLock = NSLock()
    private nonisolated static let timestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private nonisolated static func formatTimestamp(_ date: Date) -> String {
        timestampFormatterLock.withLock { timestampFormatter.string(from: date) }
    }

    nonisolated static func defaultLogFileURL() -> URL {
        FileManager.default.transcriptedLogsDirURL
            .appendingPathComponent("debug.log", isDirectory: false)
    }

    /// The app uses the default debug.log; tests may supply an owned file and
    /// hold initialization behind an explicit dependency.
    init(
        logFileURL: URL = AppLogSink.defaultLogFileURL(),
        initialWriteDependency: Task<Void, Never>? = nil
    ) {
        logFilePath = logFileURL.path
        let path = logFilePath
        pendingWrite = Task.detached(priority: .utility) { [fileWriter] in
            await initialWriteDependency?.value
            await fileWriter.reset(at: path)
            await fileWriter.append("\n--- Session started \(ISO8601DateFormatter().string(from: Date())) ---\n")
        }
    }

    nonisolated static func sanitizedLogMessage(_ message: String) -> String {
        ObservabilityTextRedactor.redact(message)
    }

    func log(_ message: String) {
        guard !message.isEmpty else { return }
        log { message }
    }

    /// Runs message assembly and regex redaction off `@MainActor` while
    /// preserving the call-site timestamp, strict FIFO line order, and flush
    /// guarantees.
    func log(_ buildMessage: @escaping @Sendable () -> String) {
        let capturedAt = Date()
        let previousWrite = pendingWrite
        pendingWrite = Task.detached(priority: .utility) { [fileWriter] in
            let raw = buildMessage()
            let sanitized = raw.isEmpty ? "" : Self.sanitizedLogMessage(raw)
            let line: String? = sanitized.isEmpty
                ? nil
                : "[\(Self.formatTimestamp(capturedAt))] \(sanitized)\n"
            await previousWrite?.value
            if let line {
                await fileWriter.append(line)
            }
        }
    }

    /// Waits for the writes admitted before this call, including initialization.
    func flush() async {
        await pendingWrite?.value
    }
}
