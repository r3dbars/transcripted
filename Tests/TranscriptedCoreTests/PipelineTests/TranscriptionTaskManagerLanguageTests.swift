import Combine
import FluidAudio
import XCTest
@testable import TranscriptedCore

@available(macOS 14.0, *)
extension TranscriptionTaskManagerMetadataTests {
    func testSavedRetranscriptionLanguagePreservesSelectionNotDetectedGuess() throws {
        let url = tempDirectory.appendingPathComponent("language.md")
        try "---\ntranscription_language: fi\ntranscription_language_resolved: fi\n---\n".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(TranscriptionTaskManager.savedLanguageSelection(from: url), .explicit(code: "fi"))
        try "---\ntranscription_language: auto\ntranscription_language_resolved: fi\n---\n".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(TranscriptionTaskManager.savedLanguageSelection(from: url), .automatic)
        try "---\ntitle: Legacy\n---\n".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(TranscriptionTaskManager.savedLanguageSelection(from: url), .automatic)
        XCTAssertEqual(TranscriptionTaskManager.savedLanguageSelection(from: nil), .automatic)
    }

    /// The promise behind "Transcribe again in…": a picked language is the one
    /// the engine runs with and the one the replaced transcript records,
    /// over the language it was saved with. No pick keeps the saved one.
    func testSavedRetranscriptionRunsAndRecordsThePickedLanguage() async throws {
        let cases: [(picked: TranscriptionLanguageSelection?, expected: String)] = [
            (.explicit(code: "de"), "de"),
            (.automatic, "auto"),
            (nil, "fi"),
        ]
        for (index, testCase) in cases.enumerated() {
            let engine = LanguageRecordingSpeechEngine()
            let manager = makeManager(
                speechToText: engine,
                diarization: MetadataStubDiarizationEngine(segments: singleSpeakerSegments(duration: 3)),
                statsStore: MetadataCapturingStatsStore()
            )
            let audio = tempDirectory.appendingPathComponent("audio/language-\(index).wav")
            try writeMonoWAV(to: audio, duration: 3)
            let transcriptID = UUID()
            let transcript = tempDirectory.appendingPathComponent("transcripts/Language-\(index).md")
            try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
            try ("---\ncapture_type: meeting\ntranscript_id: \"\(transcriptID.uuidString)\"\n"
                 + "title: Synthetic three-language meeting\ntranscription_language: fi\n---\n\n"
                 + "## Full Transcript\n\nSynthetic original words.\n")
                .write(to: transcript, atomically: true, encoding: .utf8)

            manager.startSavedAudioRetranscription(
                micURL: nil, systemURL: audio, outputFolder: transcript.deletingLastPathComponent(),
                replacementTranscriptURL: transcript, languageSelection: testCase.picked,
                expectedReplacementTranscriptID: transcriptID
            )
            let work = try XCTUnwrap(manager.activeTasks.values.first)
            await work.value
            manager.cleanupPendingNaming()

            let expectedSelection = try XCTUnwrap(TranscriptionLanguageSelection(rawValue: testCase.expected))
            XCTAssertEqual(engine.resolvedSelections, [expectedSelection], "case \(index): the engine resolves the picked language")
            XCTAssertFalse(engine.transcribedSelections.isEmpty, "case \(index): the audio was transcribed")
            XCTAssertTrue(engine.transcribedSelections.allSatisfy { $0 == expectedSelection },
                          "case \(index): every segment runs in the picked language")
            let values = try XCTUnwrap(TranscriptFrontmatter.readValues(from: transcript))
            XCTAssertEqual(values["transcription_language"], testCase.expected,
                           "case \(index): the replaced transcript records the language it was run in")
            XCTAssertEqual(values["transcript_id"], transcriptID.uuidString, "case \(index): it replaced the same meeting")
            let saved = try String(contentsOf: transcript, encoding: .utf8)
            XCTAssertTrue(saved.contains("Synthetic retranscribed words."),
                          "case \(index): the file holds the new run, not the untouched original")
            XCTAssertFalse(saved.contains("Synthetic original words."), "case \(index): the original body was replaced")
        }
    }

    func testFailedAudioRetentionPersistsRequestedLanguage() throws {
        let manager = makeManager()
        let mic = tempDirectory.appendingPathComponent("audio/language.wav")
        try writeMonoWAV(to: mic, duration: 3)
        let id = UUID()
        XCTAssertTrue(manager.addFailedTranscriptionRetainingAvailableAudio(
            micAudioURL: mic, systemAudioURL: nil, errorMessage: "test failure", taskId: id,
            archiveAudio: false, languageSelection: .explicit(code: "fi")
        ))
        XCTAssertEqual(manager.failedTranscriptionManager.failedTranscriptions.first { $0.id == id }?.languageSelection, .explicit(code: "fi"))
        let reloaded = makeManager()
        XCTAssertEqual(reloaded.failedTranscriptionManager.failedTranscriptions.first { $0.id == id }?.languageSelection, .explicit(code: "fi"))
    }

    func testShutdownPreservesCapturedJobLanguage() async throws {
        let manager = makeManager()
        let mic = tempDirectory.appendingPathComponent("audio/shutdown-language.wav")
        try writeMonoWAV(to: mic, duration: 3)
        let id = UUID()
        manager.startTranscription(
            taskId: id, micURL: mic, systemURL: nil,
            outputFolder: tempDirectory.appendingPathComponent("transcripts"),
            languageSelection: .explicit(code: "fi")
        )
        let task = manager.activeTasks[id]
        XCTAssertEqual(manager.preserveActiveTranscriptionsForShutdown(errorMessage: "test shutdown"), 1)
        XCTAssertEqual(manager.failedTranscriptionManager.failedTranscriptions.first { $0.id == id }?.languageSelection, .explicit(code: "fi"))
        await task?.value
    }
}

/// Records which language each call was asked for, and answers like an
/// engine that can be told one (Whisper).
@available(macOS 14.0, *)
@MainActor
final class LanguageRecordingSpeechEngine: SpeechToTextEngine {
    nonisolated let objectWillChange = ObservableObjectPublisher()
    var isReady = true
    private(set) var resolvedSelections: [TranscriptionLanguageSelection] = []
    private(set) var transcribedSelections: [TranscriptionLanguageSelection] = []

    func initialize() async { isReady = true }
    func cleanup() { isReady = false }

    func resolveLanguage(representativeSamples: [[Float]], selection: TranscriptionLanguageSelection) async throws -> TranscriptionLanguageContext {
        resolvedSelections.append(selection)
        if case .explicit(let code) = selection {
            return .init(selection: selection, languageCode: code, resolution: .explicit)
        }
        return .init(selection: selection, languageCode: nil, resolution: .automaticUncertain)
    }

    func transcribeSegment(samples: [Float], source: AudioSource) async throws -> String {
        "Synthetic retranscribed words."
    }

    func transcribeSegment(samples: [Float], source: AudioSource, language: TranscriptionLanguageContext) async throws -> String {
        transcribedSelections.append(language.selection)
        return "Synthetic retranscribed words."
    }
}
