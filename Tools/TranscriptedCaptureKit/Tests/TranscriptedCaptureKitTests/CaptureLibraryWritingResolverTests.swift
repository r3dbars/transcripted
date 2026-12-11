import XCTest
@testable import TranscriptedCaptureKit

/// Writing-folder resolution: `<capture-library>/writing`, following every
/// rule meetings and dictations follow. All fixtures live under a temp home.
final class CaptureLibraryWritingResolverTests: XCTestCase {
    private var tempHome: URL!

    override func setUpWithError() throws {
        tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempHome)
    }

    func testDefaultWritingDirIsBesideMeetingsAndDictations() {
        let resolved = CaptureLibraryResolver.resolve(environment: [:], homeDirectory: tempHome)

        XCTAssertEqual(paths(resolved.writingDirs), [path("Library/Application Support/Transcripted/captures/writing")])
        XCTAssertEqual(paths(resolved.meetingDirs), [path("Library/Application Support/Transcripted/captures/meetings")])
        XCTAssertEqual(resolved.resolutionSource, .defaultCaptures)
    }

    func testWritingEnvOverrideWinsAndLeavesOtherKindsAlone() {
        let override = tempHome.appendingPathComponent("my-writing", isDirectory: true)
        let resolved = CaptureLibraryResolver.resolve(
            environment: ["TRANSCRIPTED_WRITING_DIR": override.path],
            homeDirectory: tempHome
        )

        XCTAssertEqual(paths(resolved.writingDirs), [override.standardizedFileURL.path])
        XCTAssertEqual(paths(resolved.meetingDirs), [path("Library/Application Support/Transcripted/captures/meetings")])
        XCTAssertEqual(resolved.resolutionSource, .envKindDirs)
    }

    func testOtherKindOverridesWithoutWritingOverrideReadNoWritingFolder() {
        // A harness that isolates meetings and dictations must not fall
        // through to the app library's writing folder.
        let meetings = tempHome.appendingPathComponent("iso/meetings", isDirectory: true)
        let dictations = tempHome.appendingPathComponent("iso/dictations", isDirectory: true)

        let isolated = CaptureLibraryResolver.resolve(
            meetingsDir: meetings.path,
            dictationsDir: dictations.path,
            environment: [:],
            homeDirectory: tempHome
        )
        XCTAssertEqual(isolated.writingDirs, [])
        XCTAssertEqual(isolated.resolutionSource, .envKindDirs)
    }

    func testSharedDataDirWithSubfoldersUsesWritingSubfolder() throws {
        let sharedRoot = tempHome.appendingPathComponent("shared", isDirectory: true)
        try FileManager.default.createDirectory(
            at: sharedRoot.appendingPathComponent("writing", isDirectory: true),
            withIntermediateDirectories: true
        )

        let resolved = CaptureLibraryResolver.resolve(
            environment: ["TRANSCRIPTED_DATA_DIR": sharedRoot.path],
            homeDirectory: tempHome
        )

        XCTAssertEqual(paths(resolved.writingDirs), [sharedRoot.appendingPathComponent("writing").standardizedFileURL.path])
        XCTAssertEqual(paths(resolved.meetingDirs), [sharedRoot.appendingPathComponent("meetings").standardizedFileURL.path])
        XCTAssertEqual(resolved.resolutionSource, .envDataDir)
    }

    func testPreferenceDerivesWritingFromCaptureLibrary() throws {
        let preferencesDir = tempHome.appendingPathComponent("Library/Preferences", isDirectory: true)
        let library = tempHome.appendingPathComponent("preferred-captures", isDirectory: true)
        try FileManager.default.createDirectory(at: preferencesDir, withIntermediateDirectories: true)
        let plistData = try PropertyListSerialization.data(
            fromPropertyList: ["transcriptSaveLocation": library.path],
            format: .xml,
            options: 0
        )
        try plistData.write(to: preferencesDir.appendingPathComponent("app.transcripted.Transcripted.plist"))

        let resolved = CaptureLibraryResolver.resolve(environment: [:], homeDirectory: tempHome)

        XCTAssertEqual(resolved.resolutionSource, .appPreference)
        XCTAssertEqual(paths(resolved.writingDirs), [library.appendingPathComponent("writing").standardizedFileURL.path])
    }

    func testRealAppWrittenManifestFixtureResolvesWritingFolder() throws {
        // golden.json is real output from the app's manifest writer; the
        // reader must land on `<captureLibraryDirectory>/writing`.
        let fixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Tests/Fixtures/mcp-directories-manifest/golden.json")
        let fixtureData = try Data(contentsOf: fixtureURL)
        let root = tempHome.appendingPathComponent("Library/Application Support/Transcripted", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try fixtureData.write(to: root.appendingPathComponent("mcp-directories.json"))

        struct Golden: Decodable { let captureLibraryDirectory: String }
        let golden = try JSONDecoder().decode(Golden.self, from: fixtureData)
        let expected = URL(fileURLWithPath: golden.captureLibraryDirectory)
            .appendingPathComponent("writing").standardizedFileURL.path

        let resolved = CaptureLibraryResolver.resolve(environment: [:], homeDirectory: tempHome)

        XCTAssertEqual(resolved.resolutionSource, .appManifest)
        XCTAssertEqual(paths(resolved.writingDirs), [expected])
    }

    // MARK: - Helpers

    private func paths(_ urls: [URL]) -> [String] {
        urls.map(\.standardizedFileURL.path)
    }

    private func path(_ relative: String) -> String {
        tempHome.appendingPathComponent(relative).standardizedFileURL.path
    }
}
