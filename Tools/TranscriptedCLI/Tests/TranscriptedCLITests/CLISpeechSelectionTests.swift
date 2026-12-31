import ArgumentParser
import Foundation
import XCTest
@testable import transcripted_cli

final class CLISpeechSelectionTests: XCTestCase {
    private func withSettings(_ test: (UserDefaults, [String: String]) throws -> Void) throws {
        let domain = "test.transcripted.cli.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        try test(defaults, ["TRANSCRIPTED_APP_DEFAULTS_DOMAIN": domain])
    }

    func testReadsAppChoiceAndLanguageOncePerCommand() throws {
        try withSettings { defaults, environment in
            func read() throws -> CLISpeechSelection {
                try CLISpeechSelection.resolve(override: nil, modelsDir: nil, environment: environment)
            }
            XCTAssertEqual(try read().model, .parakeetTDTv3)
            TranscriptionModelPreferences.setPreferredModel(.cohereNano, userDefaults: defaults)
            defaults.set("es", forKey: "meetingTranscriptionLanguage")
            let snapshot = try read()
            XCTAssertEqual(snapshot.model, .cohereNano)
            XCTAssertEqual(snapshot.language, "es")
            defaults.set("tinyasr", forKey: "transcription-model-preference")
            XCTAssertEqual(try read().model, .tinyASR)
            XCTAssertEqual(snapshot.model, .cohereNano)
            defaults.set("whisper-large-v3", forKey: "transcription-model-preference")
            XCTAssertEqual(try read().model, .whisperLargeV3Turbo)
            XCTAssertEqual(defaults.string(forKey: "transcription-model-preference"), "whisper-large-v3")
        }
    }

    func testOverrideWinsWithoutWritingTheAppSelection() throws {
        try withSettings { defaults, environment in
            TranscriptionModelPreferences.setPreferredModel(.cohereNano, userDefaults: defaults)
            let transcribe = try Transcribe.parse(["speech.wav", "--model", "PARAKEET"])
            let selection = try CLISpeechSelection.resolve(override: transcribe.model, modelsDir: nil, environment: environment)
            XCTAssertEqual(selection.model, .parakeetTDTv3)
            let command = try ImportAudio.parse(["--model", "Whisper", "speech.wav"])
            XCTAssertEqual(try CLISpeechSelection.resolve(override: command.model, modelsDir: nil, environment: environment).model, .whisperLargeV3Turbo)
            XCTAssertEqual(TranscriptionModelPreferences.preferredModel(userDefaults: defaults), .cohereNano)
        }
    }

    func testRedirectingOutputKeepsAppPreferencesButHarnessesStayIsolated() {
        XCTAssertEqual(CLISpeechSelection.appDomain(environment: ["TRANSCRIPTED_DATA_DIR": "/tmp/example"]), "com.justinbetker.draft")
        XCTAssertEqual(CLISpeechSelection.appDomain(environment: ["TRANSCRIPTED_MEETINGS_DIR": "/tmp/example"]), "com.justinbetker.draft")
        XCTAssertNil(CLISpeechSelection.appDomain(environment: ["TRANSCRIPTED_AUTOMATED_HARNESS": "1"]))
        XCTAssertNil(CLISpeechSelection.appDomain(environment: ["TRANSCRIPTED_CONTAINER_DIR": "/tmp/example"]))
    }

    #if TRANSCRIPTEDCLI_WITH_MEETING_IMPORT
    func testShortWhisperSegmentBorrowsVoicedAudioAcrossBoundary() {
        let tone = (0..<4_000).map { Float(sin(2 * Double.pi * 200 * Double($0) / 16_000)) }
        let silence = [Float](repeating: 0, count: tone.count)
        XCTAssertFalse(CLIWhisper.isSilentPhrase("Thanks.", start: 0.1, end: 0.12, samples: tone))
        XCTAssertTrue(CLIWhisper.isSilentPhrase("Thanks.", start: 0.1, end: 0.12, samples: silence))
        XCTAssertFalse(CLIWhisper.isSilentPhrase("Thanks.", start: 0.1, end: 0.1, samples: silence))
    }

    func testImportAcceptsRenamedUltraAndLegacyV3WithoutSubstitutingASibling() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        func staged(_ name: String) throws -> URL {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            for file in ParakeetLocalModelPolicy.loadedFileNames {
                try Data().write(to: folder.appendingPathComponent(file))
            }
            return folder
        }
        func resolve(_ folder: URL) throws -> URL? {
            try MeetingImportModels.resolve(modelsDir: folder.path, diarizationModelsDir: nil,
                                            noDownload: false, environment: [:],
                                            bundledResourceDirectories: [], homeDirectory: root).stagedParakeet
        }
        let ultra = try staged("renamed")
        try Data().write(to: ultra.appendingPathComponent(ParakeetModelVariant.localInstallMarkerFileName))
        XCTAssertEqual(try resolve(ultra), ultra)
        let legacy = try staged("parakeet-tdt-0.6b-v3-coreml")
        XCTAssertEqual(try resolve(legacy), legacy)
        _ = try staged("parakeet-tdt-0.6b-v3")
        XCTAssertThrowsError(try resolve(root.appendingPathComponent("absent")))
    }

    func testImportedMeetingUsesSelectedEngineAndExplicitLanguage() {
        let selection = CLISpeechSelection(model: .cohereNano, language: "es", modelsDir: nil)
        XCTAssertEqual(selection.descriptor.identifier, "cohere_nano_local")
        XCTAssertEqual(selection.descriptor.displayName, "Cohere Nano")
        XCTAssertEqual(selection.languageContext.selection.rawValue, "es")
        XCTAssertEqual(selection.languageContext.languageCode, "es")
        XCTAssertEqual(selection.languageContext.resolution.rawValue, "explicit")
    }
    #endif

    func testEveryPickerNameAndIDIsAccepted() throws {
        for model in TranscriptionModelChoice.allCases {
            for alias in [model.title, model.rawValue.uppercased(), model.transcriptionEngineDisplayName] {
                XCTAssertEqual(try CLISpeechSelection.parse(alias), model)
            }
        }
    }

    func testUnknownModelReportsChoicesForBothCommands() {
        for command: ParsableCommand.Type in [Transcribe.self, ImportAudio.self] {
            XCTAssertThrowsError(try command.parse(["speech.wav", "--model", "no-such-model"])) { error in
                let message = command.message(for: error)
                XCTAssertTrue(message.contains("no-such-model"))
                for model in TranscriptionModelChoice.allCases {
                    XCTAssertTrue(message.contains(model.rawValue))
                }
            }
        }
    }

    func testHelpExplainsAppDefaultAndOverrides() {
        for command: ParsableCommand.Type in [Transcribe.self, ImportAudio.self] {
            let help = command.helpMessage(columns: 200)
            XCTAssertTrue(help.contains("--model <model>"))
            XCTAssertTrue(help.contains("app's selected Voice model"))
            XCTAssertTrue(help.contains("cohere-nano"))
            XCTAssertTrue(help.contains("tinyasr"))
        }
    }

    func testExplicitFolderSelectsParakeetAndRejectsConflictingOverride() throws {
        try withSettings { defaults, environment in
            TranscriptionModelPreferences.setPreferredModel(.cohereNano, userDefaults: defaults)
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: folder) }
            func resolve(_ name: String? = nil) throws -> TranscriptionModelChoice {
                try CLISpeechSelection.resolve(override: name, modelsDir: folder.path, environment: environment).model
            }
            XCTAssertEqual(try resolve(), .parakeetTDTv3)
            XCTAssertThrowsError(try resolve("cohere-nano"))
            try Data().write(to: folder.appendingPathComponent(ParakeetModelVariant.localInstallMarkerFileName))
            XCTAssertEqual(try resolve(), .parakeetUltraExperimental)
            XCTAssertThrowsError(try resolve("parakeet"))
        }
    }

    #if TRANSCRIPTEDCLI_WITH_TRANSCRIPTION
    func testMissingLocalModelFailsWithDownloadGuidanceAndChoices() async throws {
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let selection = CLISpeechSelection(model: .parakeetTDTv3, language: nil, modelsDir: empty.path)
        do {
            _ = try await CLISpeechEngine.load(selection, log: { _ in })
            XCTFail("An explicit missing folder must not fall back to a cache or download.")
        } catch {
            let message = Transcribe.message(for: error)
            XCTAssertTrue(message.contains("not downloaded"))
            XCTAssertTrue(message.contains("Settings"))
            XCTAssertTrue(message.contains("cohere-nano"))
            XCTAssertTrue(message.contains("tinyasr"))
        }
    }
    #endif
}
