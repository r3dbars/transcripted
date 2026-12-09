import XCTest
@testable import transcripted_qa

final class ValidatorTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranscriptedQATests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testYAMLParserReadsInlineAndBlockLists() {
        let parser = YAMLParser(content: """
        ---
        title: "Release QA"
        transcription_engine: parakeet_local
        sources:
          - mic
          - system_audio
        tags: [release, qa]
        ---
        ## Transcript
        Body
        """)

        XCTAssertTrue(parser.hasFrontmatter)
        XCTAssertEqual(parser.value(for: "title"), "Release QA")
        XCTAssertEqual(parser.value(for: "sources"), "mic, system_audio")
        XCTAssertEqual(parser.value(for: "tags"), "release, qa")
        XCTAssertTrue(parser.body.contains("## Transcript"))
    }

    func testTranscriptValidatorReportsMalformedMarkdownFrontmatter() throws {
        try "not markdown at all".write(
            to: tempRoot.appendingPathComponent("Call_2026-04-18_14-43-40.md"),
            atomically: true,
            encoding: .utf8
        )

        let results = TranscriptValidator(directory: tempRoot).validate()

        XCTAssertTrue(results.contains {
            $0.status == .fail
                && $0.check == "transcript/yaml-present"
                && ($0.detail ?? "").contains("No YAML frontmatter found")
        })
    }

    func testTranscriptValidatorIgnoresLocalSummarySidecars() throws {
        try """
        ---
        capture_type: meeting_summary
        source_transcript: "Call_2026-04-18_14-43-40.md"
        summary_model: mlx-community/gemma-4-12B-it-4bit
        ---
        ## Summary
        Local summary text.
        """.write(
            to: tempRoot.appendingPathComponent("Call_2026-04-18_14-43-40.summary.md"),
            atomically: true,
            encoding: .utf8
        )
        try """
        ---
        title: "Call"
        date: "2026-04-18"
        time: "14:43:40"
        duration: "600"
        transcription_engine: "parakeet_local"
        diarization_engine: "pyannote_offline"
        sources: [mic, system_audio]
        capture_quality: "excellent"
        mic_utterances: "1"
        system_utterances: "1"
        total_word_count: "12"
        ---
        ## Transcript
        Speaker 1: Hello.
        """.write(
            to: tempRoot.appendingPathComponent("Call_2026-04-18_14-43-40.md"),
            atomically: true,
            encoding: .utf8
        )

        let results = TranscriptValidator(directory: tempRoot).validate()

        XCTAssertFalse(results.contains { $0.target == "Call_2026-04-18_14-43-40.summary.md" })
        XCTAssertFalse(results.contains { $0.status == .fail })
    }

    func testTranscriptValidatorAcceptsEverySupportedLocalEngine() throws {
        for engine in [
            "parakeet_local",
            "parakeet_v2_local",
            "whisper_large_v3_turbo_local",
            "whisper_large_v3_local",
            "apple_speech_local",
            "parakeet_ultra_local",
            "cohere_nano_local",
            "cohere_transcribe_2b_local",
        ] {
            try writeTranscriptWithEngine(engine)
        }

        let results = TranscriptValidator(directory: tempRoot).validate()
        let engineResults = results.filter { $0.check == "transcript/yaml-engine-stt" }
        XCTAssertEqual(engineResults.count, 8)
        XCTAssertTrue(engineResults.allSatisfy { $0.status == .pass })
        XCTAssertFalse(results.contains { $0.status == .fail })
    }

    func testTranscriptValidatorRejectsUnknownLocalEngine() throws {
        try writeTranscriptWithEngine("parakeet_unknown_local")

        let results = TranscriptValidator(directory: tempRoot).validate()
        let engineResult = try XCTUnwrap(results.first { $0.check == "transcript/yaml-engine-stt" })
        XCTAssertEqual(engineResult.status, .fail)
        XCTAssertEqual(engineResult.detail, "Expected supported local STT engine, got parakeet_unknown_local")
    }

    func testTranscriptValidatorAcceptsCurrentAndLegacyDiarizationEngines() throws {
        for engine in ["nemotron_offline", "pyannote_offline", "none"] {
            try writeTranscript(named: "Call_diarize_\(engine)", replacing: "diarization_engine: nemotron_offline", with: "diarization_engine: \(engine)")
        }

        let results = TranscriptValidator(directory: tempRoot).validate()
        let engineResults = results.filter { $0.check == "transcript/yaml-engine-diarize" }
        XCTAssertEqual(engineResults.count, 3)
        XCTAssertTrue(engineResults.allSatisfy { $0.status == .pass })
    }

    func testTranscriptValidatorRejectsUnknownDiarizationEngine() throws {
        try writeTranscript(named: "Call_diarize_unknown", replacing: "diarization_engine: nemotron_offline", with: "diarization_engine: sortformer_cloud")

        let results = TranscriptValidator(directory: tempRoot).validate()
        let engineResult = try XCTUnwrap(results.first { $0.check == "transcript/yaml-engine-diarize" })
        XCTAssertEqual(engineResult.status, .fail)
        XCTAssertEqual(engineResult.detail, "Expected supported diarization engine, got sortformer_cloud")
    }

    private func writeTranscript(named name: String, replacing target: String, with replacement: String) throws {
        try TestDataGenerator(outputDir: tempRoot).generateTranscript(
            name: name, utteranceCount: 1, speakerCount: 1
        )
        let file = tempRoot.appendingPathComponent("\(name).md")
        let original = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(original.contains(target), "generator output changed; update this test's target line")
        try original.replacingOccurrences(of: target, with: replacement)
            .write(to: file, atomically: true, encoding: .utf8)
    }

    private func writeTranscriptWithEngine(_ engine: String) throws {
        let name = "Call_\(engine)"
        try TestDataGenerator(outputDir: tempRoot).generateTranscript(
            name: name, utteranceCount: 1, speakerCount: 1
        )
        let file = tempRoot.appendingPathComponent("\(name).md")
        let content = try String(contentsOf: file, encoding: .utf8)
            .replacingOccurrences(of: "transcription_engine: parakeet_local", with: "transcription_engine: \(engine)")
        try content.write(to: file, atomically: true, encoding: .utf8)
    }

    func testDictationValidatorRequiresDictationDayEvidence() throws {
        try """
        ---
        title: "Dictations for 2026-05-18"
        date: 2026-05-18
        capture_type: dictation_day
        ---

        # Dictations for May 18, 2026

        ## 8:45 AM - Verify the release checklist

        Entry ID: `dictation-20260518-084500-000`
        Captured: 2026-05-18T13:45:00.000Z
        Words: 9

        Verify the release checklist before touching the signed build.
        """.write(
            to: tempRoot.appendingPathComponent("Dictations_2026-05-18.md"),
            atomically: true,
            encoding: .utf8
        )

        let results = DictationValidator(directory: tempRoot).validate()

        XCTAssertTrue(results.contains { $0.status == .pass && $0.check == "dictation/files-exist" })
        XCTAssertTrue(results.contains { $0.status == .pass && $0.check == "dictation/capture-type" })
        XCTAssertTrue(results.contains { $0.status == .pass && $0.check == "dictation/entry-ids" })
        XCTAssertFalse(results.contains { $0.status == .fail })
    }

    func testRenamedDictationDayIsDiscoveredValidatedAndNotTreatedAsMeeting() throws {
        try """
        ---
        capture_type: dictation_day
        date: 2026-11-09
        ---

        ## 9:00 AM - Fixture

        Entry ID: `fixture-id`
        Captured: 2026-11-09T15:00:00Z
        Words: 2

        Fixture body.
        """.write(to: tempRoot.appendingPathComponent("Renamed.md"), atomically: true, encoding: .utf8)
        let results = DictationValidator(directory: tempRoot).validate()
        XCTAssertTrue(results.contains { $0.check == "dictation/capture-type" && $0.status == .pass })
        XCTAssertFalse(results.contains { $0.status == .fail })
        XCTAssertFalse(TranscriptValidator(directory: tempRoot).validate().contains { $0.target == "Renamed.md" })
        let paths = QADataDirectories.resolve(meetingsDir: tempRoot.path, homeDirectory: tempRoot.appendingPathComponent("home"), environment: [:])
        XCTAssertEqual(paths.dictationsDir.standardizedFileURL, tempRoot.standardizedFileURL)
    }

    func testDictationValidatorWarnsWhenNoDictationFilesExist() {
        let results = DictationValidator(directory: tempRoot).validate()

        XCTAssertTrue(results.contains {
            $0.status == .warn
                && $0.check == "dictation/files-exist"
                && ($0.detail ?? "").contains("No dictation markdown files found")
        })
    }

    func testDictationValidatorIgnoresMeetingMarkdownInSharedFolders() throws {
        try """
        ---
        title: "Shared legacy meeting"
        date: "2026-05-18"
        time: "14:43:40"
        duration: "600"
        transcription_engine: "parakeet_local"
        diarization_engine: "pyannote_offline"
        capture_type: meeting
        ---

        ## Transcript
        Speaker 1: Hello.
        """.write(
            to: tempRoot.appendingPathComponent("Shared_Meeting_2026-05-18.md"),
            atomically: true,
            encoding: .utf8
        )

        let results = DictationValidator(directory: tempRoot).validate()

        XCTAssertTrue(results.contains { $0.status == .warn && $0.check == "dictation/files-exist" })
        XCTAssertFalse(results.contains { $0.check == "dictation/capture-type" })
        XCTAssertFalse(results.contains { $0.status == .fail })
    }

    func testPathOptionsInferSiblingDictationsForExplicitMeetingsPath() throws {
        let captureRoot = tempRoot.appendingPathComponent("captures", isDirectory: true)
        let meetingsDir = captureRoot.appendingPathComponent("meetings", isDirectory: true)
        let dictationsDir = captureRoot.appendingPathComponent("dictations", isDirectory: true)
        try FileManager.default.createDirectory(at: meetingsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dictationsDir, withIntermediateDirectories: true)

        let resolved = QADataDirectories.resolve(meetingsDir: meetingsDir.path, fileManager: .default)

        XCTAssertEqual(resolved.meetingsDir.path, meetingsDir.path)
        XCTAssertEqual(resolved.dictationsDir.path, dictationsDir.path)
    }

    func testPathOptionsInferChildDictationsForFixtureRootPath() throws {
        let dictationsDir = tempRoot.appendingPathComponent("dictations", isDirectory: true)
        try FileManager.default.createDirectory(at: dictationsDir, withIntermediateDirectories: true)

        let resolved = QADataDirectories.resolve(meetingsDir: tempRoot.path, fileManager: .default)

        XCTAssertEqual(resolved.meetingsDir.path, tempRoot.path)
        XCTAssertEqual(resolved.dictationsDir.path, dictationsDir.path)
    }

    func testExplicitLegacyMeetingsPathInfersCanonicalLegacyDictationsPath() throws {
        let legacyRoot = tempRoot.appendingPathComponent(
            "Library/Application Support/Draft", isDirectory: true)
        let legacyMeetings = legacyRoot.appendingPathComponent(
            "meetings/transcripts", isDirectory: true)

        let resolved = QADataDirectories.resolve(
            meetingsDir: legacyMeetings.path,
            fileManager: .default,
            homeDirectory: tempRoot,
            environment: [:]
        )

        XCTAssertEqual(
            resolved.dictationsDir.path,
            legacyRoot.appendingPathComponent("dictations/transcripts", isDirectory: true).path
        )
    }

    func testDefaultResolutionKeepsExistingLegacyCaptureFallbacks() throws {
        let home = try XCTUnwrap(tempRoot)
        let legacyRoot = home.appendingPathComponent(
            "Library/Application Support/Draft", isDirectory: true)
        let legacyMeetings = legacyRoot.appendingPathComponent(
            "meetings/transcripts", isDirectory: true)
        let legacyDictations = legacyRoot.appendingPathComponent(
            "dictations/transcripts", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyMeetings, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacyDictations, withIntermediateDirectories: true)
        try sampleMeetingMarkdown.write(
            to: legacyMeetings.appendingPathComponent("Call_legacy.md"),
            atomically: true,
            encoding: .utf8
        )
        try sampleDictationMarkdown.write(
            to: legacyDictations.appendingPathComponent("Dictations_2026-05-18.md"),
            atomically: true,
            encoding: .utf8
        )

        let resolved = QADataDirectories.resolve(
            fileManager: .default,
            homeDirectory: home,
            environment: [:]
        )

        XCTAssertEqual(resolved.meetingDirs.map(\.standardizedFileURL.path), [
            legacyMeetings.standardizedFileURL.path,
        ])
        XCTAssertEqual(resolved.dictationDirs.map(\.standardizedFileURL.path), [
            legacyDictations.standardizedFileURL.path,
        ])
        XCTAssertEqual(
            resolved.stateDir.path,
            home.appendingPathComponent("Library/Application Support/Transcripted/state").path
        )
        XCTAssertEqual(
            resolved.logFilePath,
            home.appendingPathComponent("Library/Application Support/Transcripted/logs/app.jsonl").path
        )
    }

    func testDefaultResolutionScansPrimaryAndLegacyCaptureDirectories() throws {
        let home = try XCTUnwrap(tempRoot)
        let currentRoot = home.appendingPathComponent(
            "Library/Application Support/Transcripted/captures", isDirectory: true)
        let currentMeetings = currentRoot.appendingPathComponent("meetings", isDirectory: true)
        let currentDictations = currentRoot.appendingPathComponent("dictations", isDirectory: true)
        let legacyMeetings = home.appendingPathComponent(
            "Library/Application Support/Draft/meetings/transcripts", isDirectory: true)
        let legacyDictations = home.appendingPathComponent(
            "Library/Application Support/Draft/dictations/transcripts", isDirectory: true)
        try FileManager.default.createDirectory(at: currentMeetings, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: currentDictations, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacyMeetings, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacyDictations, withIntermediateDirectories: true)
        try sampleMeetingMarkdown.write(
            to: currentMeetings.appendingPathComponent("Call_current.md"),
            atomically: true,
            encoding: .utf8
        )
        try sampleMeetingMarkdown.write(
            to: legacyMeetings.appendingPathComponent("Call_legacy.md"),
            atomically: true,
            encoding: .utf8
        )
        try sampleDictationMarkdown.write(
            to: currentDictations.appendingPathComponent("Dictations_2026-05-17.md"),
            atomically: true,
            encoding: .utf8
        )
        try sampleDictationMarkdown.write(
            to: legacyDictations.appendingPathComponent("Dictations_2026-05-18.md"),
            atomically: true,
            encoding: .utf8
        )

        let resolved = QADataDirectories.resolve(
            fileManager: .default,
            homeDirectory: home,
            environment: [:]
        )

        XCTAssertEqual(resolved.meetingDirs.map(\.standardizedFileURL.path), [
            currentMeetings.standardizedFileURL.path,
            legacyMeetings.standardizedFileURL.path,
        ])
        XCTAssertEqual(resolved.dictationDirs.map(\.standardizedFileURL.path), [
            currentDictations.standardizedFileURL.path,
            legacyDictations.standardizedFileURL.path,
        ])

        let transcriptTargets = Set(validateTranscripts(in: resolved.meetingDirs).map(\.target))
        XCTAssertTrue(transcriptTargets.contains("Call_current.md"))
        XCTAssertTrue(transcriptTargets.contains("Call_legacy.md"))

        let dictationTargets = Set(validateDictations(in: resolved.dictationDirs).map(\.target))
        XCTAssertTrue(dictationTargets.contains("Dictations_2026-05-17.md"))
        XCTAssertTrue(dictationTargets.contains("Dictations_2026-05-18.md"))
    }

    func testDefaultResolutionKeepsAppOwnedStateForRelocatedCaptureLibrary() throws {
        let home = try XCTUnwrap(tempRoot)
        let preferencesDir = home.appendingPathComponent("Library/Preferences", isDirectory: true)
        let captureLibrary = home.appendingPathComponent("Documents/Transcripted", isDirectory: true)
        try FileManager.default.createDirectory(at: preferencesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: captureLibrary.appendingPathComponent("meetings", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: captureLibrary.appendingPathComponent("dictations", isDirectory: true),
            withIntermediateDirectories: true
        )

        let plistData = try PropertyListSerialization.data(
            fromPropertyList: ["transcriptSaveLocation": captureLibrary.path],
            format: .xml,
            options: 0
        )
        try plistData.write(
            to: preferencesDir.appendingPathComponent("app.transcripted.Transcripted.plist")
        )

        let resolved = QADataDirectories.resolve(
            fileManager: .default,
            homeDirectory: home,
            environment: [:]
        )

        XCTAssertEqual(resolved.meetingsDir.path, captureLibrary.appendingPathComponent("meetings").path)
        XCTAssertEqual(resolved.dictationsDir.path, captureLibrary.appendingPathComponent("dictations").path)
        XCTAssertEqual(
            resolved.stateDir.path,
            home.appendingPathComponent("Library/Application Support/Transcripted/state").path
        )
        XCTAssertEqual(
            resolved.logFilePath,
            home.appendingPathComponent("Library/Application Support/Transcripted/logs/app.jsonl").path
        )
    }

    func testLogValidatorAcceptsStableJSONLFields() throws {
        let logURL = tempRoot.appendingPathComponent("app.jsonl")
        try """
        {"t":"2026-05-18T12:00:00Z","l":"info","s":"app","m":"started"}
        {"t":"2026-05-18T12:00:01Z","l":"debug","s":"audio.mic","m":"ready"}
        """.write(to: logURL, atomically: true, encoding: .utf8)

        let results = LogValidator(logPath: logURL.path).validate()

        XCTAssertTrue(results.contains { $0.status == .pass && $0.check == "logs/jsonl-valid" })
        XCTAssertTrue(results.contains { $0.status == .pass && $0.check == "logs/jsonl-required-keys" })
        XCTAssertTrue(results.contains { $0.status == .pass && $0.check == "logs/jsonl-valid-levels" })
        XCTAssertTrue(results.contains { $0.status == .pass && $0.check == "logs/jsonl-valid-subsystems" })
    }

    func testLogValidatorFailsMissingStableJSONLFields() throws {
        let logURL = tempRoot.appendingPathComponent("app.jsonl")
        try """
        {"t":"2026-05-18T12:00:00Z","l":"info","s":"app"}
        """.write(to: logURL, atomically: true, encoding: .utf8)

        let results = LogValidator(logPath: logURL.path).validate()

        XCTAssertTrue(results.contains {
            $0.status == .fail
                && $0.check == "logs/jsonl-required-keys"
                && ($0.detail ?? "").contains("t/l/s/m")
        })
    }

    func testValidationReportExitsNonZeroOnlyForFailures() {
        XCTAssertEqual(
            ValidationReport(results: [.pass("ok", target: "fixture"), .warn("warn", target: "fixture", detail: "heads up")]).exitCode,
            0
        )
        XCTAssertEqual(
            ValidationReport(results: [.fail("bad", target: "fixture", detail: "broken")]).exitCode,
            1
        )
    }

    func testUIAutomationSmokeReportExitCodesSeparateIncompleteFromFailure() {
        var incompleteBuilder = UIAutomationSmokeReportBuilder(
            runID: "fixture",
            appBundlePath: "build/Transcripted.app",
            reportPath: nil
        )
        incompleteBuilder.add(.pass("app-bundle", "Built app bundle exists", target: "build/Transcripted.app"))
        incompleteBuilder.add(.incomplete(
            "accessibility-permission",
            "Automation runner has Accessibility access",
            target: "macOS Accessibility",
            detail: "blocked"
        ))

        let incompleteReport = incompleteBuilder.build(generatedAt: Date(timeIntervalSince1970: 1_777_777_777))
        XCTAssertEqual(incompleteReport.status, .incomplete)
        XCTAssertEqual(incompleteReport.exitCode, 3)

        var failedBuilder = UIAutomationSmokeReportBuilder(
            runID: "fixture",
            appBundlePath: "build/Transcripted.app",
            reportPath: nil
        )
        failedBuilder.add(.pass("app-bundle", "Built app bundle exists", target: "build/Transcripted.app"))
        failedBuilder.add(.fail(
            "menu-identifiers",
            "Menu bar popover exposes core controls",
            target: "menubar",
            detail: "missing controls"
        ))

        let failedReport = failedBuilder.build(generatedAt: Date(timeIntervalSince1970: 1_777_777_777))
        XCTAssertEqual(failedReport.status, .fail)
        XCTAssertEqual(failedReport.exitCode, 1)
    }

    func testMenuBarAuditRowsRequireFortyPointScriptableTargets() {
        let observed = MenuBarAuditRow.manualProofTailRows.flatMap { row in
            row.targets.map { target in
                AXObservedElement(
                    identifier: target.identifier,
                    title: nil,
                    role: "AXButton",
                    description: nil,
                    help: nil,
                    isEnabled: target.requiresEnabled ?? false,
                    frame: AXFrame(x: 0, y: 0, width: 40, height: 40)
                )
            }
        }

        XCTAssertNil(MenuBarAuditRow.firstFailure(in: observed))
    }

    func testMenuBarAuditRowsAllowStateDependentDisabledActions() {
        let paste = AXObservedElement(
            identifier: "transcripted.menubar.primary.paste-last-dictation",
            title: "Paste Last Dictation",
            role: "AXButton",
            description: nil,
            help: nil,
            isEnabled: false,
            frame: AXFrame(x: 0, y: 0, width: 40, height: 40)
        )
        let updates = AXObservedElement(
            identifier: "transcripted.menubar.utility.check-updates",
            title: "Check for Updates",
            role: "AXButton",
            description: nil,
            help: nil,
            isEnabled: false,
            frame: AXFrame(x: 0, y: 0, width: 40, height: 40)
        )

        let rows = [
            MenuBarAuditRow(
                rowNumber: 29,
                title: "Audit row 29",
                targets: [MenuBarAuditTarget("transcripted.menubar.primary.paste-last-dictation", requiresEnabled: nil)],
                minimumHitSize: 40
            ),
            MenuBarAuditRow(
                rowNumber: 31,
                title: "Audit row 31",
                targets: [MenuBarAuditTarget("transcripted.menubar.utility.check-updates", requiresEnabled: nil)],
                minimumHitSize: 40
            ),
        ]

        XCTAssertNil(MenuBarAuditRow.firstFailure(in: [paste, updates], rows: rows))
    }

    func testMenuBarAuditRowsFailSmallTargets() {
        let observed = AXObservedElement(
            identifier: "transcripted.menubar.primary.start-dictation",
            title: "Start Dictation",
            role: "AXButton",
            description: nil,
            help: nil,
            isEnabled: true,
            frame: AXFrame(x: 0, y: 0, width: 39, height: 40)
        )
        let rows = [
            MenuBarAuditRow(
                rowNumber: 25,
                title: "Audit row 25",
                targets: [MenuBarAuditTarget("transcripted.menubar.primary.start-dictation")],
                minimumHitSize: 40
            ),
        ]

        let failure = MenuBarAuditRow.firstFailure(in: [observed], rows: rows)

        XCTAssertEqual(failure?.checkID, "menu-audit-row-25")
        XCTAssertTrue(failure?.detail.contains("40x40pt") == true)
    }

    func testValidationReportJSONIncludesAutomationSummaryAndFingerprints() throws {
        let generatedAt = Date(timeIntervalSince1970: 1_777_777_777)
        let report = ValidationReport(
            results: [
                .warn("transcript/yaml-capture-quality", target: "one.md", detail: "capture_quality key not present — check skipped"),
                .warn("transcript/yaml-capture-quality", target: "two.md", detail: "capture_quality key not present — check skipped"),
                .fail("artifact/md-match", target: "Call_2026-04-18_14-43-40.json", detail: "No corresponding .md file"),
            ],
            generatedAt: generatedAt
        )

        let data = try JSONEncoder().encode(report)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let automation = try XCTUnwrap(object["automation"] as? [String: Any])
        XCTAssertEqual(automation["status"] as? String, "FAIL")
        XCTAssertEqual(automation["exitCode"] as? Int, 1)
        XCTAssertEqual(automation["resultCount"] as? Int, 3)
        XCTAssertEqual(automation["failureFingerprintCount"] as? Int, 2)
        XCTAssertEqual(automation["generatedAt"] as? String, "2026-05-03T03:09:37Z")

        let fingerprints = try XCTUnwrap(object["failureFingerprints"] as? [[String: Any]])
        XCTAssertEqual(fingerprints.count, 2)

        let groupedWarning = try XCTUnwrap(
            fingerprints.first { $0["check"] as? String == "transcript/yaml-capture-quality" }
        )
        XCTAssertEqual(groupedWarning["status"] as? String, "WARN")
        XCTAssertEqual(groupedWarning["count"] as? Int, 2)
        XCTAssertEqual(
            Set((groupedWarning["targets"] as? [String]) ?? []),
            Set(["one.md", "two.md"])
        )
        XCTAssertNotNil(groupedWarning["id"] as? String)

        let groupedFailure = try XCTUnwrap(
            fingerprints.first { $0["check"] as? String == "artifact/md-match" }
        )
        XCTAssertEqual(groupedFailure["status"] as? String, "FAIL")
        XCTAssertEqual(groupedFailure["count"] as? Int, 1)
        XCTAssertEqual(groupedFailure["detail"] as? String, "No corresponding .md file")
    }

    func testValidationReportFingerprintIDDoesNotDependOnTargets() throws {
        let first = ValidationReport(results: [
            .fail("artifact/md-match", target: "one.json", detail: "No corresponding .md file"),
        ])
        let second = ValidationReport(results: [
            .fail("artifact/md-match", target: "two.json", detail: "No corresponding .md file"),
        ])

        XCTAssertEqual(
            try XCTUnwrap(first.failureFingerprints.first?.id),
            try XCTUnwrap(second.failureFingerprints.first?.id)
        )
    }

    private let sampleMeetingMarkdown = """
    ---
    capture_type: meeting
    date: 2026-05-18
    time: 14:43:40
    duration: 600
    transcription_engine: parakeet_local
    diarization_engine: pyannote_offline
    ---

    ## Transcript
    Speaker 1: Hello.
    """

    private let sampleDictationMarkdown = """
    ---
    capture_type: dictation_day
    date: 2026-05-18
    ---

    # Dictations for May 18, 2026
    """

}
