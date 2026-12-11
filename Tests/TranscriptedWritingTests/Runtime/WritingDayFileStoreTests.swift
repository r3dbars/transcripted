import Foundation
import Testing
@testable import TranscriptedWritingCore
@testable import TranscriptedWritingRuntime

/// Every test works in its own temporary folder; nothing here touches the
/// real capture library or `~/Library/Application Support/Transcripted/`.
@Suite("Save my writing day files on disk")
struct WritingDayFileStoreTests {
    private static let slack = "com.tinyspeck.slackmacgap"
    private static let start: Int64 = 1_790_350_931_387

    @Test("Delete all removes only Writing_*.md directly inside the writing folder")
    func deleteAllValidatesPaths() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let fileManager = FileManager.default
        try WritingDayFileStore.append(section: "a", header: "h", fileName: "Writing_2026-09-24.md", in: sandbox.writing)
        try WritingDayFileStore.append(section: "b", header: "h", fileName: "Writing_2026-09-25.md", in: sandbox.writing)
        let stale = sandbox.writing.appendingPathComponent(".writing-append-stale.tmp")
        try Data().write(to: stale)
        let notes = sandbox.writing.appendingPathComponent("notes.md")
        try Data("mine".utf8).write(to: notes)
        let nested = sandbox.writing.appendingPathComponent("archive", isDirectory: true)
        try fileManager.createDirectory(at: nested, withIntermediateDirectories: true)
        let nestedDay = nested.appendingPathComponent("Writing_2026-01-01.md")
        try Data("older".utf8).write(to: nestedDay)
        let outside = sandbox.root.appendingPathComponent("Writing_2026-09-25.md")
        try Data("outside".utf8).write(to: outside)
        let linkTarget = sandbox.root.appendingPathComponent("target.md")
        try Data("linked".utf8).write(to: linkTarget)
        try fileManager.createSymbolicLink(
            at: sandbox.writing.appendingPathComponent("Writing_2026-09-26.md"),
            withDestinationURL: linkTarget
        )

        // A symlink it would have to follow means not everything could go.
        #expect(!WritingDayFileStore.deleteAll(in: sandbox.writing))
        #expect(!fileManager.fileExists(atPath: sandbox.writing.appendingPathComponent("Writing_2026-09-24.md").path))
        #expect(!fileManager.fileExists(atPath: sandbox.writing.appendingPathComponent("Writing_2026-09-25.md").path))
        #expect(!fileManager.fileExists(atPath: stale.path))
        #expect(fileManager.fileExists(atPath: notes.path))
        #expect(fileManager.fileExists(atPath: nestedDay.path))
        #expect(fileManager.fileExists(atPath: outside.path))
        #expect(try String(contentsOf: linkTarget, encoding: .utf8) == "linked")
    }

    @Test("The recorder writes closed entries, flushes at quit and notifies")
    func recorderEndToEnd() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let clock = Clock(Self.start + 3_000)
        let written = Written()
        let recorder = Self.recorder(sandbox: sandbox, clock: clock, written: written)

        await recorder.ingest([
            Self.typed("Pushing teh", at: Self.start),
            Self.deletion(2, session: "chain_1", at: Self.start + 1_000),
            Self.typed("he launch to Thursday", session: "chain_1", at: Self.start + 2_000),
        ])
        #expect(written.urls.isEmpty)
        recorder.closeIdleEntries()
        #expect(written.urls.isEmpty)
        clock.now = Self.start + 3_000 + 120_001
        recorder.closeIdleEntries()
        #expect(written.urls.count == 1)

        await recorder.ingest([Self.typed("Second entry here", session: "other", at: Self.start + 200_000)])
        recorder.flush()
        #expect(written.urls.count == 2)
        let file = try String(contentsOf: try #require(written.urls.last), encoding: .utf8)
        #expect(file.hasPrefix("---\ntitle: \"Writing for September 25, 2026\"\n"))
        #expect(file.components(separatedBy: "\n## ").count == 3)
        #expect(file.contains("## 10:42 AM - Pushing the launch to Thursday\n"))
        #expect(file.contains("Entry ID: `writing-20260925-104211-387-0000abcd`\n"))
        #expect(file.contains("Source app: Slack\nBundle ID: `com.tinyspeck.slackmacgap`\nWords: 5\nCharacters: 30\nAccepted words: 0\n\nPushing the launch to Thursday"))
        #expect(file.hasSuffix("\n\nSecond entry here"))
    }

    // MARK: - Helpers

    private static func date(_ milliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1_000)
    }

    private static func recorder(
        sandbox: Sandbox,
        clock: Clock,
        written: Written,
        gate: GateBox = GateBox(.init(enabled: true, historyIdentifier: "history", consentIdentifier: "consent"))
    ) -> WritingDayFileRecorder {
        let writing = sandbox.writing
        return WritingDayFileRecorder(
            directory: { writing },
            pendingDirectory: { WritingDayFileStore.resolved(sandbox.root).appendingPathComponent("pending", isDirectory: true) },
            gate: { gate.value },
            appName: { $0 == slack ? "Slack" : nil },
            now: { Self.date(clock.now) },
            timeZone: { TimeZone(identifier: "America/Chicago")! },
            locale: Locale(identifier: "en_US"),
            entryIDSuffix: { "0000abcd" },
            didWrite: { written.append($0) },
            writeProblemStarted: { _ in }
        )
    }

    private static func typed(
        _ text: String,
        id: String = UUID().uuidString,
        session: String = "chain",
        at timestamp: Int64
    ) -> PersonalHistoryEvent {
        PersonalHistoryEvent(
            id: id,
            timestampMilliseconds: timestamp,
            historyIdentifier: "history",
            consentIdentifier: "consent",
            sessionIdentifier: session,
            appBundleIdentifier: slack,
            source: .typed,
            text: text
        )!
    }

    private static func deletion(_ count: Int, session: String, at timestamp: Int64) -> PersonalHistoryEvent {
        PersonalHistoryEvent(
            deletionID: UUID().uuidString,
            timestampMilliseconds: timestamp,
            historyIdentifier: "history",
            consentIdentifier: "consent",
            sessionIdentifier: session,
            appBundleIdentifier: slack,
            deletedCharacters: count
        )!
    }

    /// A temporary capture library under the user's own temporary folder.
    private struct Sandbox {
        let root: URL
        var writing: URL { root.appendingPathComponent("writing", isDirectory: true) }

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("transcripted-writing-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int64
        init(_ value: Int64) { self.value = value }
        var now: Int64 {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private final class Written: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [URL] = []
        var urls: [URL] { lock.withLock { values } }
        func append(_ url: URL) { lock.withLock { values.append(url) } }
    }

    private final class GateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var gate: WritingDayFileRecorder.Gate
        init(_ gate: WritingDayFileRecorder.Gate) { self.gate = gate }
        var value: WritingDayFileRecorder.Gate {
            get { lock.withLock { gate } }
            set { lock.withLock { gate = newValue } }
        }
    }
}
