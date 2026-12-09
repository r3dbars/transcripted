import ArgumentParser
import XCTest
@testable import transcripted_cli

/// Promises of multi-file `transcribe` and `batch` runs, and of the files and
/// model folders they use:
///   - `batch` reads only visible audio files, never the `._name.wav`
///     AppleDouble files an exFAT card carries, or folders;
///   - a file that fails is reported and the rest still run, the finished
///     outputs are kept, and the run still exits nonzero;
///   - RTTM files end every line, so `cat *.rttm` keeps one segment per line;
///   - pyannote in `diarize` / `batch` loads from either level of a
///     `--models-dir` folder, and from the app's bundled models with no flag.
final class CLIBatchFilesTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cli-batch-files-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Batch inputs

    func testBatchReadsOnlyVisibleAudioFiles() throws {
        for name in ["REC0002.WAV", "REC0001.wav", "._REC0001.wav", ".hidden.wav", "notes.txt"] {
            try Data("x".utf8).write(to: root.appendingPathComponent(name))
        }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("folder.wav", isDirectory: true),
            withIntermediateDirectories: true
        )

        let files = try CLIBatchFiles.audioFiles(in: root, ext: "wav")

        XCTAssertEqual(files.map(\.lastPathComponent), ["REC0001.wav", "REC0002.WAV"])
    }

    func testBatchExtensionAcceptsALeadingDotAndAnyCase() throws {
        for name in ["REC0001.wav", "REC0002.WAV", "notes.m4a"] {
            try Data("x".utf8).write(to: root.appendingPathComponent(name))
        }

        for ext in [".wav", "WAV", ".WAV", "wav"] {
            let files = try CLIBatchFiles.audioFiles(in: root, ext: ext)
            XCTAssertEqual(files.map(\.lastPathComponent), ["REC0001.wav", "REC0002.WAV"], "--ext \(ext)")
        }
        XCTAssertEqual(CLIBatchFiles.normalizedExtension(".WAV"), "wav")
    }

    // MARK: - One bad file

    private struct Unreadable: Error {}

    func testAFailedFileIsReportedAndTheRestStillRun() async throws {
        var reported: [Int] = []
        var ran: [String] = []

        let outcome = try await CLIBatchFiles.runEach(
            ["one.mp4", "broken.webm", "three.mov"],
            onFailure: { index, _ in reported.append(index) }
        ) { _, name -> String in
            ran.append(name)
            if name.hasSuffix(".webm") { throw Unreadable() }
            return "transcript of \(name)"
        }

        XCTAssertEqual(ran, ["one.mp4", "broken.webm", "three.mov"])
        XCTAssertEqual(outcome.outputs, ["transcript of one.mp4", "transcript of three.mov"])
        XCTAssertEqual(outcome.failures.map(\.index), [1])
        XCTAssertEqual(reported, [1])
    }

    func testCancellingStopsTheRun() async {
        var ran: [Int] = []
        do {
            _ = try await CLIBatchFiles.runEach([1, 2, 3], onFailure: { _, _ in }) { _, item -> Int in
                ran.append(item)
                if item == 2 { throw CancellationError() }
                return item
            }
            XCTFail("Cancellation must stop the run")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(ran, [1, 2])
    }

    func testARunWithFailuresExitsNonzeroWithoutTheUsageBlock() {
        let error = CLIBatchFiles.SomeFilesFailed(failed: 1, total: 3)
        XCTAssertFalse(Batch.exitCode(for: error).isSuccess)
        XCTAssertNotEqual(Batch.exitCode(for: error), .validationFailure)
        XCTAssertEqual(Batch.message(for: error), "1 of 3 files failed.")
    }

    // MARK: - RTTM files

    func testRTTMFilesConcatenateOneSegmentPerLine() throws {
        let first = root.appendingPathComponent("a.rttm").path
        let second = root.appendingPathComponent("b.rttm").path
        try RTTMText.output(fileId: "a", segments: [("S1", 0, 1), ("S2", 1, 2)], to: first)
        try RTTMText.output(fileId: "b", segments: [("S1", 0, 3)], to: second)

        let joined = try String(contentsOfFile: first, encoding: .utf8)
            + String(contentsOfFile: second, encoding: .utf8)
        let lines = joined.split(separator: "\n", omittingEmptySubsequences: false)

        XCTAssertEqual(lines.count, 4, "three segments, then the final newline")
        XCTAssertEqual(lines.last, "")
        XCTAssertTrue(lines.dropLast().allSatisfy { $0.hasPrefix("SPEAKER ") })
    }

    // MARK: - pyannote model folders

    private func makeModels(at directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in CLIDiarizationModels.requiredPaths {
            try Data().write(to: directory.appendingPathComponent(name))
        }
    }

    func testModelsDirWorksAtEitherFolderLevel() throws {
        let staged = root.appendingPathComponent("staged", isDirectory: true)
        let inner = staged.appendingPathComponent("speaker-diarization", isDirectory: true)
        try makeModels(at: inner)

        XCTAssertEqual(
            CLIDiarizationModels.pyannoteLoadDirectory(modelsDir: inner.path, bundledResourceDirectories: [])?.path,
            staged.path
        )
        XCTAssertEqual(
            CLIDiarizationModels.pyannoteLoadDirectory(modelsDir: staged.path, bundledResourceDirectories: [])?.path,
            staged.path
        )
    }

    func testNoModelsDirUsesTheAppsBundledModelsBeforeTheCache() throws {
        let resources = root.appendingPathComponent("Transcripted.app/Contents/Resources", isDirectory: true)
        let bundled = resources.appendingPathComponent("offline-diarizer-models", isDirectory: true)
        try makeModels(at: bundled.appendingPathComponent("speaker-diarization", isDirectory: true))

        XCTAssertEqual(
            CLIDiarizationModels.pyannoteLoadDirectory(modelsDir: nil, bundledResourceDirectories: [resources])?.path,
            bundled.path
        )
        XCTAssertNil(
            CLIDiarizationModels.pyannoteLoadDirectory(modelsDir: nil, bundledResourceDirectories: []),
            "No bundled app models means FluidAudio's own cache"
        )
    }
}
