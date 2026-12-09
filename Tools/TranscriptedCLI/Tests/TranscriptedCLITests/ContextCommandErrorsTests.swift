import ArgumentParser
import Foundation
import XCTest
@testable import transcripted_cli

/// Promises of the context commands' input checks and errors:
///   - `--date-from` / `--date-to` take only a real `YYYY-MM-DD` day, and a
///     range that can't match is refused instead of printing "No results";
///   - the `--speaker` note names the kind that was skipped;
///   - a capture that isn't there is a runtime failure (exit 1, no usage
///     block), not a misuse of the command (exit 64);
///   - `add-dictionary-words` with no words says what to type, not a JSON
///     request.
final class ContextCommandErrorsTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cli-context-errors-\(UUID().uuidString)", isDirectory: true)
        for name in ["meetings", "dictations", "writing"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(name, isDirectory: true),
                withIntermediateDirectories: true
            )
        }
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func dir(_ name: String) -> String {
        root.appendingPathComponent(name, isDirectory: true).path
    }

    // MARK: - Date filters

    func testDateFiltersAcceptRealDays() throws {
        XCTAssertNoThrow(try ContextRecent.parse(["--date-from", "2026-02-28", "--date-to", "2026-12-01"]))
        XCTAssertNoThrow(try ContextSearch.parse(["roadmap", "--date-from", "2024-02-29"]))
        XCTAssertNoThrow(try ListDictations.parse(["--date-to", "2026-12-01"]))
        XCTAssertNoThrow(try ListWriting.parse(["--date-from", "2026-12-01", "--date-to", "2026-12-01"]))
    }

    func testDateFiltersRefuseDaysThatCanNeverMatch() {
        for value in ["2026-12-1", "2026-1-01", "26-12-01", "2026/12/01", "2026-13-01", "2026-02-30", "yesterday", ""] {
            XCTAssertThrowsError(try ContextRecent.parse(["--date-from", value]), value) { error in
                XCTAssertEqual(ContextRecent.exitCode(for: error), .validationFailure, value)
                XCTAssertTrue(ContextRecent.message(for: error).contains("YYYY-MM-DD"), value)
            }
            XCTAssertThrowsError(try ListDictations.parse(["--date-to", value]), value)
            XCTAssertThrowsError(try ListWriting.parse(["--date-to", value]), value)
            XCTAssertThrowsError(try ContextSearch.parse(["roadmap", "--date-from", value]), value)
        }
    }

    func testABackwardsRangeIsRefused() {
        XCTAssertThrowsError(try ContextSearch.parse(["roadmap", "--date-from", "2026-12-09", "--date-to", "2026-12-01"])) { error in
            XCTAssertTrue(ContextSearch.message(for: error).contains("is after --date-to"))
        }
    }

    // MARK: - Speaker note

    func testSpeakerNoteNamesWritingWhenWritingWasAskedFor() throws {
        // A meetings override and no writing override reads no writing folder.
        let command = try ContextSearch.parse([
            "roadmap", "--kind", "writing", "--speaker", "Avery",
            "--meetings-dir", dir("meetings"), "--dictations-dir", dir("dictations"), "--json",
        ])
        let document = try runJSON(command)
        XCTAssertEqual(document.notes, ["Note: --speaker only matches meetings; writing skipped."])
    }

    func testSpeakerNoteForEachKind() throws {
        let cases: [(kind: String, writingDir: Bool, note: String)] = [
            ("dictation", true, "dictations"),
            ("writing", true, "writing"),
            ("all", true, "dictations and writing"),
            ("all", false, "dictations"),
        ]
        for testCase in cases {
            var arguments = [
                "roadmap", "--kind", testCase.kind, "--speaker", "Avery",
                "--meetings-dir", dir("meetings"), "--dictations-dir", dir("dictations"), "--json",
            ]
            if testCase.writingDir { arguments += ["--writing-dir", dir("writing")] }
            let document = try runJSON(try ContextSearch.parse(arguments))
            XCTAssertEqual(
                document.notes,
                ["Note: --speaker only matches meetings; \(testCase.note) skipped."],
                "\(testCase)"
            )
        }
    }

    // MARK: - Missing captures

    func testAMissingCaptureIsARuntimeFailureNotMisuse() throws {
        let commands: [ParsableCommand] = [
            try ReadMeeting.parse(["Planning_2026-12-01", "--meetings-dir", dir("meetings")]),
            try ReadDictation.parse(["Dictations_2026-12-01", "--dictations-dir", dir("dictations")]),
            try ReadWriting.parse(["Writing_2026-12-01", "--writing-dir", dir("writing")]),
        ]
        for parsed in commands {
            var command = parsed
            XCTAssertThrowsError(try command.run(), "\(type(of: command))") { error in
                let type = type(of: command)
                XCTAssertEqual(type.exitCode(for: error), .failure, "\(type)")
                XCTAssertTrue(type.message(for: error).contains("not found"), "\(type)")
                XCTAssertFalse(type.fullMessage(for: error).contains("Usage:"), "\(type)")
            }
        }
    }

    // MARK: - add-dictionary-words

    func testNoDictionaryWordsAsksForWordsTheCLIWay() {
        XCTAssertThrowsError(try AddDictionaryWords.parse([])) { error in
            let message = AddDictionaryWords.message(for: error)
            XCTAssertEqual(AddDictionaryWords.exitCode(for: error), .validationFailure)
            XCTAssertTrue(message.contains("add-dictionary-words"), message)
            XCTAssertFalse(message.contains("{"), message)
        }
    }

    // MARK: - Helpers

    private func runJSON(_ command: ContextSearch) throws -> CLIContextResultsDocument {
        let pipe = Pipe()
        let original = dup(STDOUT_FILENO)
        fflush(stdout)
        dup2(pipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        var thrown: Error?
        do { try command.run() } catch { thrown = error }
        fflush(stdout)
        dup2(original, STDOUT_FILENO)
        close(original)
        try pipe.fileHandleForWriting.close()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        if let thrown { throw thrown }
        return try JSONDecoder().decode(CLIContextResultsDocument.self, from: data)
    }
}
