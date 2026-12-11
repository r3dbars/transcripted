import XCTest
@testable import TranscriptedCore

/// Promise: Core log redaction scrubs paths, emails, URLs, secrets, and
/// sensitive metadata keys while preserving the 9-key diagnostic boundary
/// profile; FileLogger enforces owner-only 0700/0600 permissions, respects test
/// disablement by default, and round-trips all JSON control characters.
@available(macOS 14.0, *)
final class LogPrivacySanitizerTests: XCTestCase {

    // MARK: - LogPrivacySanitizer Text & 9-Key Profile

    func testSanitizeTextRedactsPrivateDataAndPreservesPlainMessages() {
        XCTAssertEqual(LogPrivacySanitizer.sanitizeText(""), "")
        XCTAssertEqual(LogPrivacySanitizer.sanitizeText("   \n\t  "), "")
        XCTAssertEqual(
            LogPrivacySanitizer.sanitizeText(" Meeting started successfully. "),
            "Meeting started successfully."
        )
        XCTAssertEqual(
            LogPrivacySanitizer.sanitizeText("Failed to write to /Users/jane/output.txt: no permission"),
            "Failed to write to [redacted-path]: no permission"
        )
        XCTAssertEqual(
            LogPrivacySanitizer.sanitizeText("Contact jane@example.com or see https://example.com/path?x=1"),
            "Contact [redacted-email] or see [redacted-url]"
        )
        XCTAssertEqual(
            LogPrivacySanitizer.sanitizeText(#"{"speaker_name":"Jane Doe"}"#),
            #"{"speaker_name":"[redacted-sensitive-value]"}"#
        )
        XCTAssertEqual(
            LogPrivacySanitizer.sanitizeText("meeting_title=Weekly Sync"),
            "meeting_title=[redacted-sensitive-value]"
        )

        let punctuationPath = LogPrivacySanitizer.sanitizeText(
            "Failed /Users/jane/Client, Secret/meeting.md; archived /Users/jane/Decks/Customer) Roadmap/final.md status=failed"
        )
        XCTAssertFalse(punctuationPath.contains("/Users/jane/"))
        XCTAssertFalse(punctuationPath.contains("Secret/meeting.md"))
        XCTAssertFalse(punctuationPath.contains("Roadmap/final.md"))
        XCTAssertTrue(punctuationPath.contains("[redacted-path]"))
        XCTAssertTrue(punctuationPath.contains("status=failed"))
    }

    func testSanitizeTextAppliesNineKeyDiagnosticPathBoundaryProfile() {
        // Core logs preserve exactly these 9 diagnostic key=value suffixes after
        // an extensionless absolute path; any other key is absorbed as part of
        // the redacted path.
        let coreDiagnosticKeys = [
            "attempt", "code", "duration", "error", "event",
            "operation", "reason", "stage", "status",
        ]
        for key in coreDiagnosticKeys {
            let input = "Failed /Users/jane/Private Folder \(key)=sample"
            XCTAssertEqual(
                LogPrivacySanitizer.sanitizeText(input),
                "Failed [redacted-path] \(key)=sample",
                "core 9-key profile must terminate extensionless paths before \(key)="
            )
        }

        for nonProfileKey in ["owner", "project", "subsystem"] {
            let input = "Failed /Users/jane/Private Folder \(nonProfileKey)=secret"
            XCTAssertEqual(
                LogPrivacySanitizer.sanitizeText(input),
                "Failed [redacted-path]",
                "non-profile key \(nonProfileKey)= must stay absorbed into the redacted path"
            )
        }
    }

    // MARK: - LogPrivacySanitizer Metadata

    func testSanitizeMetadataAllowlistsSafeKeysRedactsSensitiveKeysAndDropsBlanks() {
        XCTAssertNil(LogPrivacySanitizer.sanitizeMetadata(nil))
        XCTAssertNil(LogPrivacySanitizer.sanitizeMetadata(["note": "   "]))

        let sanitized = LogPrivacySanitizer.sanitizeMetadata([
            "inputDeviceClass": "usb",
            "outputDeviceClass": "builtin",
            "systemOutputDeviceClass": "builtin",
            "audio_duration_s": "12.3",
            "speakers": "3",
            "transcriptId": "recording-123",
            "filePath": "/Users/jane/output.txt",
            "speakerName": "Jane Doe",
            "audioPath": "/Users/jane/rec.wav",
            "transcriptText": "hello world",
            "device": "Jane's AirPods Pro",
            "profileName": "Bob Customer",
            "note": "contact me at jane@example.com",
            "blank": "   ",
        ])

        XCTAssertEqual(sanitized?["inputDeviceClass"], "usb")
        XCTAssertEqual(sanitized?["outputDeviceClass"], "builtin")
        XCTAssertEqual(sanitized?["systemOutputDeviceClass"], "builtin")
        XCTAssertEqual(sanitized?["audio_duration_s"], "12.3")
        XCTAssertEqual(sanitized?["speakers"], "3")
        XCTAssertEqual(sanitized?["transcriptId"], "recording-123")
        XCTAssertEqual(sanitized?["filePath"], "[redacted-sensitive-value]")
        XCTAssertEqual(sanitized?["speakerName"], "[redacted-sensitive-value]")
        XCTAssertEqual(sanitized?["audioPath"], "[redacted-sensitive-value]")
        XCTAssertEqual(sanitized?["transcriptText"], "[redacted-sensitive-value]")
        XCTAssertEqual(sanitized?["device"], "[redacted-sensitive-value]")
        XCTAssertEqual(sanitized?["profileName"], "[redacted-sensitive-value]")
        XCTAssertEqual(sanitized?["note"], "contact me at [redacted-email]")
        XCTAssertNil(sanitized?["blank"])
    }

    // MARK: - FileLogger Permissions, Redaction, Trimming & Escaping

    private func makeOwnedFixtureRoot(prefix: String) throws -> (root: URL, paths: CoreStoragePaths) {
        let manager = FileManager.default
        let parent = manager.temporaryDirectory.resolvingSymlinksInPath()
        let leaf = "\(prefix)-\(UUID().uuidString)"
        let root = parent.appendingPathComponent(leaf, isDirectory: true)
        addTeardownBlock {
            let resolved = root.resolvingSymlinksInPath()
            guard resolved.deletingLastPathComponent() == parent,
                  resolved.lastPathComponent == leaf else {
                XCTFail("Logging fixture escaped its owned root")
                return
            }
            try? manager.removeItem(at: resolved)
        }
        let paths = CoreStoragePaths(
            transcripts: root.appendingPathComponent("captures/meetings", isDirectory: true),
            speakerDB: root.appendingPathComponent("state/speakers.sqlite"),
            statsDB: root.appendingPathComponent("state/stats.sqlite"),
            failedQueue: root.appendingPathComponent("state/failed_transcriptions.json"),
            speakerClips: root.appendingPathComponent("tmp/recordings/speaker_clips", isDirectory: true),
            audioCaptures: root.appendingPathComponent("tmp/recordings", isDirectory: true),
            logs: root.appendingPathComponent("logs", isDirectory: true)
        )
        return (root, paths)
    }

    func testFileLoggerEnforcesOwnerOnlyPermissionsAndTrimsOversizedLogs() throws {
        let (_, paths) = try makeOwnedFixtureRoot(prefix: "FileLoggerPermissions")
        let logURL = paths.logs.appendingPathComponent("app.jsonl")

        // Explicit isDisabledOverride: false enables writing into the temp log path
        // even when TRANSCRIPTED_DISABLE_FILE_LOGGER=1 is set in the environment.
        let logger = FileLogger(paths: paths, isDisabledOverride: false)
        logger.write(level: "info", subsystem: "app", message: "hello", metadata: nil)
        logger.flush()

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: paths.logs.path)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: logURL.path)
        XCTAssertEqual(dirAttrs[.posixPermissions] as? NSNumber, NSNumber(value: 0o700), "logs dir must be 0700")
        XCTAssertEqual(fileAttrs[.posixPermissions] as? NSNumber, NSNumber(value: 0o600), "app.jsonl must be 0600")

        // Write an oversized 2,105-line log with broader 0644 perms and verify startup trim + 0600 restore.
        let lines = (0..<2105).map { index in
            #"{"t":"2026-04-14T00:00:00.000Z","l":"info","s":"app","m":"line-\#(index)"}"#
        }
        try (lines.joined(separator: "\n") + "\n").write(to: logURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o644)], ofItemAtPath: logURL.path)

        _ = FileLogger(paths: paths, isDisabledOverride: false)

        let trimmedLines = try String(contentsOf: logURL, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(trimmedLines.count, 1500)
        let firstObject = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(trimmedLines[0].utf8)) as? [String: Any])
        XCTAssertEqual(firstObject["m"] as? String, "line-605")
        let trimmedAttrs = try FileManager.default.attributesOfItem(atPath: logURL.path)
        XCTAssertEqual(trimmedAttrs[.posixPermissions] as? NSNumber, NSNumber(value: 0o600), "trimmed log must stay 0600")
    }

    func testFileLoggerRedactsMessagesMetadataAndAppendsAcrossInstances() throws {
        let (_, paths) = try makeOwnedFixtureRoot(prefix: "FileLoggerPrivacy")
        let first = FileLogger(paths: paths, isDisabledOverride: false)
        let second = FileLogger(paths: paths, isDisabledOverride: false)

        first.write(
            level: "error",
            subsystem: "pipeline",
            message: "DICTATION | started (parakeet, Jane's AirPods Pro) from Janes-MacBook-Pro.local /Users/jane/Customer Sync.md for person@example.com with token sk-private speaker_name=Alice Customer",
            metadata: [
                "audio_duration_s": "12.3",
                "audio": "/Users/jane/Private/raw.wav",
                "error": "Read /Users/jane/Private/audio.wav with Bearer abc123",
                "name": "Alice Customer",
            ]
        )
        first.flush()
        second.write(level: "info", subsystem: "app", message: "second-entry", metadata: nil)
        second.flush()

        let lines = try String(contentsOf: paths.logs.appendingPathComponent("app.jsonl"), encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        XCTAssertEqual(lines.count, 2)

        let firstObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        let message = try XCTUnwrap(firstObj["m"] as? String)
        let metadata = try XCTUnwrap(firstObj["d"] as? [String: String])
        XCTAssertFalse(message.contains("Jane's AirPods Pro"))
        XCTAssertFalse(message.contains("Janes-MacBook-Pro.local"))
        XCTAssertFalse(message.contains("/Users/jane/"))
        XCTAssertFalse(message.contains("person@example.com"))
        XCTAssertFalse(message.contains("sk-private"))
        XCTAssertFalse(message.contains("Alice Customer"))
        XCTAssertTrue(message.contains("(parakeet, [redacted-sensitive-value])"))
        XCTAssertTrue(message.contains("[redacted-host]"))
        XCTAssertEqual(metadata["audio_duration_s"], "12.3")
        XCTAssertEqual(metadata["audio"], "[redacted-sensitive-value]")
        XCTAssertEqual(metadata["name"], "[redacted-sensitive-value]")
        XCTAssertFalse(metadata["error"]?.contains("/Users/jane/") == true)
        XCTAssertFalse(metadata["error"]?.contains("Bearer abc123") == true)

        let secondObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any])
        XCTAssertEqual(secondObj["m"] as? String, "second-entry")
    }

    func testDefaultLoggerSkipsWritesInTestProcessWithoutCreatingDirectories() throws {
        let (root, paths) = try makeOwnedFixtureRoot(prefix: "FileLoggerDisabled")
        let logger = FileLogger(paths: paths)
        logger.write(level: "info", subsystem: "app", message: "should-not-write", metadata: nil)
        logger.flush()

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: root.path),
            "Disabled/test-process logger must not create the log directory or its parents"
        )
    }

    func testAllControlCharactersRoundTripInEveryJSONField() throws {
        let (_, paths) = try makeOwnedFixtureRoot(prefix: "FileLoggerControlCharacters")
        let values = (0..<32).map { "prefix" + String(UnicodeScalar($0)!) + "\\\" café 🦊 suffix" }

        let logger = FileLogger(paths: paths, isDisabledOverride: false)
        for value in values {
            logger.writeSanitized(level: value, subsystem: value, message: value, metadata: [value: value])
        }
        logger.flush()

        let bytes = try Data(contentsOf: paths.logs.appendingPathComponent("app.jsonl"))
        let rows = bytes.split(separator: 0x0a)
        XCTAssertEqual(rows.count, values.count, "One complete JSON object per write")
        for (row, expected) in zip(rows, values) {
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(row)) as? [String: Any])
            XCTAssertEqual(object["l"] as? String, expected)
            XCTAssertEqual(object["s"] as? String, expected)
            XCTAssertEqual(object["m"] as? String, expected)
            XCTAssertEqual(object["d"] as? [String: String], [expected: expected])
        }
    }
}
