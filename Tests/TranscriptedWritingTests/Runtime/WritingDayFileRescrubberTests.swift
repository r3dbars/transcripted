import Foundation
import Testing
@testable import TranscriptedWritingCore
@testable import TranscriptedWritingRuntime

/// Promises for re-scrubbing day files already on disk. Fixtures are built
/// with `WritingDayFileFormatter`, so they match what the app writes. Disk
/// tests use their own temporary `writing` folder, never the real library.
@Suite("Save my writing re-scrubs existing day files")
struct WritingDayFileRescrubberTests {
    private static let start: Int64 = 1_790_350_931_387
    private static let slack = "com.tinyspeck.slackmacgap"
    private static let mail = "com.apple.mail"
    private static let terminal = "com.apple.Terminal"
    private static let timeZone = TimeZone(identifier: "America/Chicago")!
    private static let locale = Locale(identifier: "en_US")
    private static let redactedPassword = "\u{27E8}redacted:password\u{27E9}"

    @Test("A clean file isn't rewritten")
    func cleanFileUnchanged() {
        let file = Self.file([
            Self.section("Pushing the launch to Thursday", app: Self.slack, at: Self.start),
            Self.section("cd ~/code\ngit status", app: Self.terminal, at: Self.start + 30_000),
            Self.section("Thanks for the notes, see you at 10:30", app: Self.mail, at: Self.start + 90_000),
        ])
        #expect(WritingDayFileRescrubber.rescrubbed(file, timeZone: Self.timeZone, locale: Self.locale) == nil)
    }

    @Test("Secrets redact in place with updated title, counts, capped accepted words, and token-only sections kept")
    func secretRedactedTitleCountsAndTokenOnlyKept() throws {
        let before = Self.section("Pushing the launch to Thursday", app: Self.slack, at: Self.start)
        let after = Self.section("Thanks for the notes, see you at 10:30", app: Self.mail, at: Self.start + 300_000)
        let dirty = Self.file([
            before,
            Self.section("the wifi password is sunshine", app: Self.slack, at: Self.start + 60_000),
            Self.section("Tr0ub4dor&3", app: Self.slack, at: Self.start + 120_000),
            Self.section("ssh-keygen -t ed25519\ncorrect horse battery staple", app: Self.terminal, at: Self.start + 180_000, accepted: 6),
            after,
        ])
        let result = try #require(WritingDayFileRescrubber.rescrubbed(dirty, timeZone: Self.timeZone, locale: Self.locale))
        let expected = Self.file([
            before,
            Self.section("the wifi password is \(Self.redactedPassword)", app: Self.slack, at: Self.start + 60_000),
            Self.section(Self.redactedPassword, app: Self.slack, at: Self.start + 120_000),
            Self.section("ssh-keygen -t ed25519\n\(Self.redactedPassword)", app: Self.terminal, at: Self.start + 180_000, accepted: 4),
            after,
        ])
        #expect(result == expected)
        #expect(!result.contains("sunshine"))
        #expect(!result.contains("Tr0ub4dor"))
        #expect(result.contains("Accepted words: 4"))
    }

    @Test("Per-app section context respects bundle IDs, survives intervening apps, and expires outside the window")
    func perAppSectionContextAndLimits() throws {
        // Same-app sudo redacts in Terminal, not Slack.
        let terminalInline = Self.file([Self.section("sudo -v\nsunshine", app: Self.terminal, at: Self.start)])
        let terminalClean = try #require(WritingDayFileRescrubber.rescrubbed(terminalInline, timeZone: Self.timeZone, locale: Self.locale))
        #expect(terminalClean == Self.file([Self.section("sudo -v\n\(Self.redactedPassword)", app: Self.terminal, at: Self.start)]))
        let slackInline = Self.file([Self.section("sudo -v\nsunshine", app: Self.slack, at: Self.start)])
        #expect(WritingDayFileRescrubber.rescrubbed(slackInline, timeZone: Self.timeZone, locale: Self.locale) == nil)

        // Terminal context survives an intervening Slack section within the 5-minute window.
        let interleaved = Self.file([
            Self.section("sudo apt update", app: Self.terminal, at: Self.start),
            Self.section("brb one sec", app: Self.slack, at: Self.start + 3_000),
            Self.section("sunshine", app: Self.terminal, at: Self.start + 70_000),
        ])
        let interleavedClean = try #require(WritingDayFileRescrubber.rescrubbed(interleaved, timeZone: Self.timeZone, locale: Self.locale))
        #expect(interleavedClean == Self.file([
            Self.section("sudo apt update", app: Self.terminal, at: Self.start),
            Self.section("brb one sec", app: Self.slack, at: Self.start + 3_000),
            Self.section(Self.redactedPassword, app: Self.terminal, at: Self.start + 70_000),
        ]))

        // Expired (10 min later) or cross-app context does not arm the prompt.
        let tenMinutes = Self.file([
            Self.section("sudo apt update", app: Self.terminal, at: Self.start),
            Self.section("sunshine", app: Self.terminal, at: Self.start + 600_000),
        ])
        #expect(WritingDayFileRescrubber.rescrubbed(tenMinutes, timeZone: Self.timeZone, locale: Self.locale) == nil)

        let otherApp = Self.file([
            Self.section("sudo apt update", app: Self.slack, at: Self.start),
            Self.section("sunshine", app: Self.terminal, at: Self.start + 5_000),
        ])
        #expect(WritingDayFileRescrubber.rescrubbed(otherApp, timeZone: Self.timeZone, locale: Self.locale) == nil)
    }

    @Test("Multi-pass rescrubbing is idempotent across sudo + tools, typo retries, and codes followed by numbers")
    func multiPassIdempotency() throws {
        // Sudo password (including letters-only) followed by ordinary commands.
        let sudoLines = ["sudo -v", "sunshine", "pytest", "deploybox", "buildall"]
        let sudoFile = Self.file(sudoLines.enumerated().map { offset, line in
            Self.section(line, app: Self.terminal, at: Self.start + Int64(offset) * 20_000)
        })
        let sudoOnce = try #require(WritingDayFileRescrubber.rescrubbed(sudoFile, timeZone: Self.timeZone, locale: Self.locale))
        #expect(!sudoOnce.contains("sunshine"))
        #expect(sudoOnce.contains("pytest") && sudoOnce.contains("deploybox") && sudoOnce.contains("buildall"))
        #expect(WritingDayFileRescrubber.rescrubbed(sudoOnce, timeZone: Self.timeZone, locale: Self.locale) == nil)
        let sudoThrice = WritingDayFileRescrubber.rescrubbed(sudoOnce, timeZone: Self.timeZone, locale: Self.locale) ?? sudoOnce
        #expect(sudoThrice == sudoOnce)

        // Mistyped sudo password + retry followed by a tool.
        let retryLines = ["sudo -v", "sunshien", "sunshine", "mytool"]
        let retryFile = Self.file(retryLines.enumerated().map { offset, line in
            Self.section(line, app: Self.terminal, at: Self.start + Int64(offset) * 20_000)
        })
        let retryOnce = try #require(WritingDayFileRescrubber.rescrubbed(retryFile, timeZone: Self.timeZone, locale: Self.locale))
        #expect(!retryOnce.contains("sunshien") && !retryOnce.contains("sunshine") && retryOnce.contains("mytool"))
        #expect(WritingDayFileRescrubber.rescrubbed(retryOnce, timeZone: Self.timeZone, locale: Self.locale) == nil)

        // Code section followed by an ordinary number section.
        let codeFile = Self.file([
            Self.section("482913", app: Self.slack, at: Self.start),
            Self.section("2026", app: Self.slack, at: Self.start + 30_000),
            Self.section("B7X9QK\n1234", app: Self.slack, at: Self.start + 60_000),
        ])
        let codeOnce = try #require(WritingDayFileRescrubber.rescrubbed(codeFile, timeZone: Self.timeZone, locale: Self.locale))
        #expect(!codeOnce.contains("482913") && codeOnce.contains("\n2026") && codeOnce.contains("\n1234"))
        #expect(WritingDayFileRescrubber.rescrubbed(codeOnce, timeZone: Self.timeZone, locale: Self.locale) == nil)
    }

    @Test("Rescrub rewrites only Writing_*.md directly in writing with 0600 permissions, announces writes, and stops when asked")
    func rescrubTouchesOnlyDayFilesWith0600Permissions() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let fm = FileManager.default
        try fm.createDirectory(at: sandbox.writing, withIntermediateDirectories: true)

        let dirty = Self.file([
            Self.section("Pushing the launch to Thursday", app: Self.slack, at: Self.start),
            Self.section("the wifi password is sunshine", app: Self.slack, at: Self.start + 60_000),
        ])
        let clean = Self.file([Self.section("Pushing the launch to Thursday", app: Self.slack, at: Self.start)])

        let dirtyDay = sandbox.writing.appendingPathComponent("Writing_2026-09-25.md")
        let cleanDay = sandbox.writing.appendingPathComponent("Writing_2026-09-24.md")
        let notes = sandbox.writing.appendingPathComponent("notes.md")
        let wrongExt = sandbox.writing.appendingPathComponent("Writing_2026-09-23.txt")
        let nested = sandbox.writing.appendingPathComponent("archive", isDirectory: true)
        let nestedDay = nested.appendingPathComponent("Writing_2026-01-01.md")
        let outside = sandbox.root.appendingPathComponent("Writing_2026-09-25.md")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        for url in [dirtyDay, notes, wrongExt, nestedDay, outside] {
            try Data(dirty.utf8).write(to: url)
        }
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dirtyDay.path)
        try Data(clean.utf8).write(to: cleanDay)
        let oldDate = Date(timeIntervalSince1970: 1_600_000_000)
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: cleanDay.path)

        let written = Announcements()
        let recorder = Self.recorder(in: sandbox, didWrite: { written.add($0.lastPathComponent) })

        let stopped = recorder.rescrubExistingDayFiles(shouldContinue: { false })
        #expect(stopped == WritingDayFileRescrubber.Outcome(filesScanned: 0, filesChanged: 0, failures: 1, skipped: 0))
        #expect(written.names.isEmpty)

        let outcome = recorder.rescrubExistingDayFiles()
        #expect(outcome == WritingDayFileRescrubber.Outcome(filesScanned: 2, filesChanged: 1, failures: 0, skipped: 0))
        #expect(written.names == ["Writing_2026-09-25.md"])
        #expect(try Self.mode(of: dirtyDay) == 0o600)
        #expect(try String(contentsOf: dirtyDay, encoding: .utf8) == Self.file([
            Self.section("Pushing the launch to Thursday", app: Self.slack, at: Self.start),
            Self.section("the wifi password is \(Self.redactedPassword)", app: Self.slack, at: Self.start + 60_000),
        ]))

        #expect(try String(contentsOf: cleanDay, encoding: .utf8) == clean)
        let cleanModified = try fm.attributesOfItem(atPath: cleanDay.path)[.modificationDate] as? Date
        #expect(cleanModified == oldDate)
        for untouched in [notes, wrongExt, nestedDay, outside] {
            #expect(try String(contentsOf: untouched, encoding: .utf8) == dirty, "\(untouched.lastPathComponent) changed")
        }
        #expect(Set(try fm.contentsOfDirectory(atPath: sandbox.writing.path)) == [
            "Writing_2026-09-25.md", "Writing_2026-09-24.md", "notes.md", "Writing_2026-09-23.txt", "archive",
        ])
    }

    @Test("Symlinks and non-UTF-8 files are skipped without following targets, while unreadable regular files fail for retry")
    func symlinkNonUTF8SkippedAndTransientReadFailureRetried() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let fm = FileManager.default
        try fm.createDirectory(at: sandbox.writing, withIntermediateDirectories: true)
        let dirty = Self.file([Self.section("the wifi password is sunshine", app: Self.slack, at: Self.start)])

        let good = sandbox.writing.appendingPathComponent("Writing_2026-09-25.md")
        try Data(dirty.utf8).write(to: good)
        let target = sandbox.root.appendingPathComponent("elsewhere.md")
        try Data(dirty.utf8).write(to: target)
        let link = sandbox.writing.appendingPathComponent("Writing_2026-09-24.md")
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        let binary = sandbox.writing.appendingPathComponent("Writing_2026-09-23.md")
        try Data([0xFF, 0xFE, 0x00, 0xC3, 0x28]).write(to: binary)
        let locked = sandbox.writing.appendingPathComponent("Writing_2026-09-22.md")
        try Data(dirty.utf8).write(to: locked)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locked.path) }

        let outcome = Self.recorder(in: sandbox).rescrubExistingDayFiles()
        #expect(outcome == WritingDayFileRescrubber.Outcome(filesScanned: 4, filesChanged: 1, failures: 1, skipped: 2))
        #expect(try String(contentsOf: target, encoding: .utf8) == dirty)
        #expect(!(try String(contentsOf: good, encoding: .utf8)).contains("sunshine"))
    }

    @Test("A rewrite is refused when the file changed or vanished since it was read")
    func replaceRefusesChangedOrVanishedFile() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        try FileManager.default.createDirectory(at: sandbox.writing, withIntermediateDirectories: true)
        let day = sandbox.writing.appendingPathComponent("Writing_2026-09-25.md")
        let read = Data(Self.file([Self.section("the wifi password is sunshine", app: Self.slack, at: Self.start)]).utf8)
        let appended = read + Data("\n\nmore".utf8)
        try appended.write(to: day)

        #expect(throws: WritingDayFileStore.StoreError.writeFailed) {
            try WritingDayFileStore.replace(dayFile: day.lastPathComponent, in: sandbox.writing, expected: read, with: Data("x".utf8))
        }
        #expect(try Data(contentsOf: day) == appended)

        try FileManager.default.removeItem(at: day)
        #expect(throws: WritingDayFileStore.StoreError.writeFailed) {
            try WritingDayFileStore.replace(dayFile: day.lastPathComponent, in: sandbox.writing, expected: read, with: Data("x".utf8))
        }
        #expect(!FileManager.default.fileExists(atPath: day.path))
    }

    // MARK: - Helpers

    private static func recorder(
        in sandbox: Sandbox,
        didWrite: @escaping @Sendable (URL) -> Void = { _ in }
    ) -> WritingDayFileRecorder {
        let folder = sandbox.writing
        let pending = WritingDayFileStore.resolved(sandbox.root).appendingPathComponent("pending", isDirectory: true)
        return WritingDayFileRecorder(
            directory: { folder },
            pendingDirectory: { pending },
            gate: { .init(enabled: true, historyIdentifier: "history", consentIdentifier: "consent") },
            appName: { _ in nil },
            timeZone: { Self.timeZone },
            locale: Self.locale,
            didWrite: didWrite
        )
    }

    private static func section(_ text: String, app: String, at milliseconds: Int64, accepted: Int = 0) -> String {
        let names = [slack: "Slack", mail: "Mail", terminal: "Terminal"]
        return WritingDayFileFormatter.section(
            .init(
                entryID: WritingDayFileFormatter.entryID(forMilliseconds: milliseconds, hexSuffix: "0000abcd", timeZone: timeZone),
                capturedAtMilliseconds: milliseconds,
                sourceAppName: names[app] ?? app,
                bundleIdentifier: app,
                wordCount: text.split(whereSeparator: \.isWhitespace).count,
                characterCount: text.count,
                acceptedWordCount: accepted,
                text: text
            ),
            timeZone: timeZone,
            locale: locale
        )
    }

    private static func file(_ sections: [String]) -> String {
        let header = WritingDayFileFormatter.dayHeader(forMilliseconds: start, timeZone: timeZone, locale: locale)
        var data: Data?
        for section in sections {
            data = WritingDayFileFormatter.contents(appending: section, to: data, header: header)
        }
        return String(decoding: data ?? Data(header.utf8), as: UTF8.self)
    }

    private static func mode(of url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    private final class Announcements: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var names: [String] { lock.withLock { stored } }
        func add(_ name: String) { lock.withLock { stored.append(name) } }
    }

    private struct Sandbox {
        let root: URL
        var writing: URL { root.appendingPathComponent("writing", isDirectory: true) }

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }
}
