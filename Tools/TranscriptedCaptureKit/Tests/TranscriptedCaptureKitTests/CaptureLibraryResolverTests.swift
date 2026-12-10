import XCTest
@testable import TranscriptedCaptureKit

final class CaptureLibraryResolverTests: XCTestCase {
    func testResolveIncludesLegacyDraftMarkdownAfterCurrentDefaults() throws {
        let tempHome = makeTempDir()
        defer { removeTempDir(tempHome) }

        let defaultMeetings = tempHome.appendingPathComponent(
            "Library/Application Support/Transcripted/captures/meetings", isDirectory: true)
        let legacyDraftMeetings = tempHome.appendingPathComponent(
            "Library/Application Support/Draft/meetings/transcripts", isDirectory: true)
        try FileManager.default.createDirectory(at: defaultMeetings, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacyDraftMeetings, withIntermediateDirectories: true)
        try sampleMeetingMarkdown.write(
            to: legacyDraftMeetings.appendingPathComponent("Call_old.md"),
            atomically: true,
            encoding: .utf8
        )

        let resolved = CaptureLibraryResolver.resolve(
            environment: [:],
            fileManager: .default,
            homeDirectory: tempHome
        )

        XCTAssertEqual(resolved.meetingDirs.map(\.standardizedFileURL.path), [
            defaultMeetings.standardizedFileURL.path,
            legacyDraftMeetings.standardizedFileURL.path,
        ])
        XCTAssertNil(resolved.sharedDataRoot)
        XCTAssertEqual(resolved.resolutionSource, .defaultCaptures)
        XCTAssertTrue(resolved.legacyFallbackAppended)
    }

    func testResolveSharedDataDirUsesSubfoldersAndReportsSharedRoot() throws {
        let tempHome = makeTempDir()
        defer { removeTempDir(tempHome) }

        let sharedRoot = tempHome.appendingPathComponent("shared-context", isDirectory: true)
        try FileManager.default.createDirectory(
            at: sharedRoot.appendingPathComponent("meetings", isDirectory: true),
            withIntermediateDirectories: true
        )

        let resolved = CaptureLibraryResolver.resolve(
            environment: ["TRANSCRIPTED_DATA_DIR": sharedRoot.path],
            fileManager: .default,
            homeDirectory: tempHome
        )

        XCTAssertEqual(resolved.meetingDirs.map(\.standardizedFileURL.path), [
            sharedRoot.appendingPathComponent("meetings", isDirectory: true).standardizedFileURL.path,
        ])
        XCTAssertEqual(resolved.dictationDirs.map(\.standardizedFileURL.path), [
            sharedRoot.appendingPathComponent("dictations", isDirectory: true).standardizedFileURL.path,
        ])
        XCTAssertEqual(resolved.sharedDataRoot?.standardizedFileURL.path, sharedRoot.standardizedFileURL.path)
        XCTAssertEqual(resolved.resolutionSource, .envDataDir)
        XCTAssertFalse(resolved.legacyFallbackAppended)
    }

    func testResolveUsesAppCaptureLibraryPreferenceWhenManifestIsMissing() throws {
        let tempHome = makeTempDir()
        defer { removeTempDir(tempHome) }

        let preferencesDir = tempHome.appendingPathComponent("Library/Preferences", isDirectory: true)
        let customCaptureLibrary = tempHome.appendingPathComponent("preferred-captures", isDirectory: true)
        try FileManager.default.createDirectory(at: preferencesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: customCaptureLibrary.appendingPathComponent("meetings", isDirectory: true),
            withIntermediateDirectories: true
        )

        let plistData = try PropertyListSerialization.data(
            fromPropertyList: ["transcriptSaveLocation": customCaptureLibrary.path],
            format: .xml,
            options: 0
        )
        try plistData.write(to: preferencesDir.appendingPathComponent("app.transcripted.Transcripted.plist"))

        let resolved = CaptureLibraryResolver.resolve(
            environment: [:],
            fileManager: .default,
            homeDirectory: tempHome
        )

        XCTAssertEqual(resolved.meetingDirs.map(\.standardizedFileURL.path), [
            customCaptureLibrary.appendingPathComponent("meetings", isDirectory: true).standardizedFileURL.path,
        ])
        XCTAssertEqual(resolved.dictationDirs.map(\.standardizedFileURL.path), [
            customCaptureLibrary.appendingPathComponent("dictations", isDirectory: true).standardizedFileURL.path,
        ])
        XCTAssertEqual(resolved.resolutionSource, .appPreference)
    }

    /// `golden.json` is real output from the app's manifest writer, so this
    /// proves the reader still agrees with what the app actually writes.
    func testResolveDecodesRealAppWrittenManifestFixture() throws {
        let tempHome = makeTempDir()
        defer { removeTempDir(tempHome) }

        let fixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // CaptureLibraryResolverTests.swift
            .deletingLastPathComponent() // TranscriptedCaptureKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // TranscriptedCaptureKit
            .deletingLastPathComponent() // Tools
            .appendingPathComponent("Tests/Fixtures/mcp-directories-manifest/golden.json")
        let fixtureData = try Data(contentsOf: fixtureURL)

        let transcriptedRoot = tempHome.appendingPathComponent(
            "Library/Application Support/Transcripted", isDirectory: true)
        try FileManager.default.createDirectory(at: transcriptedRoot, withIntermediateDirectories: true)
        try fixtureData.write(to: transcriptedRoot.appendingPathComponent("mcp-directories.json"))

        let golden = try JSONDecoder().decode(CaptureDirectoryManifestFixture.self, from: fixtureData)

        let resolved = CaptureLibraryResolver.resolve(
            environment: [:],
            fileManager: .default,
            homeDirectory: tempHome
        )

        XCTAssertEqual(resolved.meetingDirs.map(\.standardizedFileURL.path), [
            URL(fileURLWithPath: golden.meetingsDirectory).standardizedFileURL.path,
        ])
        XCTAssertEqual(resolved.dictationDirs.map(\.standardizedFileURL.path), [
            URL(fileURLWithPath: golden.dictationsDirectory).standardizedFileURL.path,
        ])
        XCTAssertEqual(resolved.resolutionSource, .appManifest)
    }

    private struct CaptureDirectoryManifestFixture: Decodable {
        let meetingsDirectory: String
        let dictationsDirectory: String
    }

    private let sampleMeetingMarkdown = """
    ---
    capture_type: meeting
    date: 2026-04-07
    time: 09:00:00
    ---

    # Old meeting
    """

    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func removeTempDir(_ dir: URL) {
        try? FileManager.default.removeItem(at: dir)
    }
}
