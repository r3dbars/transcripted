// TranscriptedStoragePathsTests.swift
// Owner-only 0700/0600 permission tightening, unsafe/relative/symlink capture
// folder rejection, MCP directory manifest round-trip, and legacy companion
// cleanup boundaries. Never touches the real user app-support container.

import Darwin
import Foundation

func testTranscriptedStoragePaths() {
    func lstatMode(_ path: String) -> Int {
        var st = stat()
        return lstat(path, &st) == 0 ? Int(st.st_mode & 0o7777) : -1
    }

    func fingerprint(of url: URL) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate
        let size = (attributes[.size] as? NSNumber)?.intValue
        return "mtime=\(modified.map { String($0) } ?? "?") size=\(size.map { String($0) } ?? "?")"
    }

    let realManifestURL = (
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
    )
        .appendingPathComponent("Transcripted", isDirectory: true)
        .appendingPathComponent("mcp-directories.json", isDirectory: false)
        .standardizedFileURL
    let realManifestBefore = fingerprint(of: realManifestURL)
    let isolatedManifestURL = FileManager.default.transcriptedMCPDirectoriesManifestURL.standardizedFileURL

    var manifestIsolated = false
    runSuite("TranscriptedStoragePaths — harness isolates MCP manifest writes inside TRANSCRIPTED_CONTAINER_DIR") {
        guard let containerRaw = ProcessInfo.processInfo.environment["TRANSCRIPTED_CONTAINER_DIR"],
              !containerRaw.isEmpty else {
            assertTrue(false, "TRANSCRIPTED_CONTAINER_DIR must be exported so tests never write to the real container")
            return
        }
        let container = URL(fileURLWithPath: containerRaw, isDirectory: true).standardizedFileURL.path
        manifestIsolated = isolatedManifestURL.path.hasPrefix(container + "/")
            && isolatedManifestURL.path != realManifestURL.path
        assertTrue(manifestIsolated, "manifest URL should stay inside the test container")
    }
    guard manifestIsolated else { return }

    // CaptureLibraryPathSafety rejects /private (where macOS temporaryDirectory lives),
    // so valid-library fixtures sit inside this checkout's owned build/ directory.
    let checkoutRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        .standardizedFileURL.resolvingSymlinksInPath()
    let fixtureRoot = checkoutRoot
        .appendingPathComponent("build/storage-path-fixtures/TranscriptedStoragePathsTests-\(UUID().uuidString)", isDirectory: true)
    let tempRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("TranscriptedStoragePathsTests-\(UUID().uuidString)", isDirectory: true)
    defer {
        try? FileManager.default.removeItem(at: fixtureRoot)
        try? FileManager.default.removeItem(at: tempRoot)
    }

    runSuite("FileManager — tightens directories to 0700 and files to 0600, including extra mode bits and symlinks") {
        let fm = FileManager.default
        let dir = tempRoot.appendingPathComponent("private-dir", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o755)

        try? fm.createPrivateDirectory(at: dir)
        assertEqual(lstatMode(dir.path), 0o700, "createPrivateDirectory must tighten existing 0755 dir to 0700")

        let file = dir.appendingPathComponent("secret.md")
        let setuidFile = dir.appendingPathComponent("setuid.md")
        let symlink = dir.appendingPathComponent("link.md")
        let dangling = dir.appendingPathComponent("dangling.md")
        fm.createFile(atPath: file.path, contents: Data("data".utf8))
        fm.createFile(atPath: setuidFile.path, contents: Data("data".utf8))
        chmod(file.path, 0o644)
        chmod(setuidFile.path, 0o4600)
        try? fm.createSymbolicLink(at: symlink, withDestinationURL: file)
        try? fm.createSymbolicLink(at: dangling, withDestinationURL: dir.appendingPathComponent("missing.md"))

        fm.restrictFileToOwnerOnly(at: file)
        fm.restrictFileToOwnerOnly(at: setuidFile)
        fm.restrictFileToOwnerOnly(at: dangling)
        fm.restrictFileToOwnerOnly(at: dir.appendingPathComponent("absent.md"))

        assertEqual(lstatMode(file.path), 0o600, "restrictFileToOwnerOnly tightens 0644 to 0600")
        assertEqual(lstatMode(setuidFile.path), 0o600, "restrictFileToOwnerOnly strips extra mode bits")
        assertFalse(fm.fileExists(atPath: dir.appendingPathComponent("missing.md").path), "dangling symlink creates nothing")
        assertFalse(fm.fileExists(atPath: dir.appendingPathComponent("absent.md").path), "absent path creates nothing")
    }

    runSuite("TranscriptedStoragePreferences — rejects unsafe, relative, traversal, file-shaped, and symlinked capture folders") {
        let fm = FileManager.default
        let suiteName = "TranscriptedStoragePathsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        try? fm.createDirectory(at: fixtureRoot, withIntermediateDirectories: true)

        for unsafePath in ["/", "/System", "/System/Library", "/Library/Preferences", "/usr/local", "/private/tmp/captures"] {
            assertFalse(
                TranscriptedStoragePreferences.isSafeCaptureLibraryURL(URL(fileURLWithPath: unsafePath, isDirectory: true)),
                "\(unsafePath) must be rejected as a capture library root"
            )
        }
        assertEqual(
            CaptureLibraryPathSafety.evaluate(URL(fileURLWithPath: "/Users/test/../System", isDirectory: true)),
            .containsParentTraversal,
            "parent traversal must be rejected before symlink resolution"
        )

        let systemLink = fixtureRoot.appendingPathComponent("link-to-system", isDirectory: true)
        try? fm.createSymbolicLink(atPath: systemLink.path, withDestinationPath: "/System")
        assertFalse(
            TranscriptedStoragePreferences.isSafeCaptureLibraryURL(systemLink),
            "symlink escaping into /System must be rejected"
        )

        // Relative paths in UserDefaults are rejected and fall back to default.
        defaults.set("relative/captures", forKey: TranscriptedStoragePreferences.captureLibraryLocationKey)
        assertNil(TranscriptedStoragePreferences.customCaptureLibraryURL(userDefaults: defaults))

        // Valid custom folder prepares meetings/dictations/writing at 0700 while preserving existing root permissions.
        let existingRoot = fixtureRoot.appendingPathComponent("ExistingLibrary", isDirectory: true)
        try? fm.createDirectory(at: existingRoot, withIntermediateDirectories: true)
        chmod(existingRoot.path, 0o755)

        assertTrue(TranscriptedStoragePreferences.setCaptureLibraryURL(existingRoot, userDefaults: defaults))
        assertEqual(TranscriptedStoragePreferences.captureLibraryURL(userDefaults: defaults).path, existingRoot.standardizedFileURL.path)
        assertEqual(lstatMode(existingRoot.path), 0o755, "existing user-chosen root preserves its permissions")
        assertEqual(lstatMode(FileManager.meetingsDirectory(in: existingRoot).path), 0o700)
        assertEqual(lstatMode(FileManager.dictationsDirectory(in: existingRoot).path), 0o700)
        assertEqual(lstatMode(FileManager.writingDirectory(in: existingRoot).path), 0o700)

        // Replacing with a file-shaped or unsafe target fails and keeps the previous valid library.
        let regularFile = fixtureRoot.appendingPathComponent("not-a-directory")
        fm.createFile(atPath: regularFile.path, contents: Data("x".utf8))
        assertFalse(TranscriptedStoragePreferences.setCaptureLibraryURL(regularFile, userDefaults: defaults))
        assertFalse(TranscriptedStoragePreferences.setCaptureLibraryURL(systemLink, userDefaults: defaults))
        assertEqual(
            TranscriptedStoragePreferences.captureLibraryURL(userDefaults: defaults).path,
            existingRoot.standardizedFileURL.path,
            "failed replacement must preserve the current valid library"
        )

        // Missing custom folder falls back without recreating it.
        let missingLibrary = fixtureRoot.appendingPathComponent("OfflineVolume/Library", isDirectory: true)
        defaults.set(missingLibrary.path, forKey: TranscriptedStoragePreferences.captureLibraryLocationKey)
        assertNil(TranscriptedStoragePreferences.customCaptureLibraryURL(userDefaults: defaults))
        assertEqual(TranscriptedStoragePreferences.unavailableCustomCaptureLibraryPath(userDefaults: defaults), missingLibrary.path)
        assertFalse(fm.fileExists(atPath: missingLibrary.path), "missing custom library must never be recreated on read")

        // Cancelled switch cleanup removes only empty folders it created.
        let cancelledRoot = fixtureRoot.appendingPathComponent("CancelledSwitch", isDirectory: true)
        let missing = TranscriptedStoragePreferences.captureLibraryFoldersMissing(at: cancelledRoot)
        assertEqual(missing.count, 4, "root plus meetings, dictations, writing are missing before prepare")
        assertTrue(TranscriptedStoragePreferences.prepareCaptureLibraryURL(cancelledRoot))
        TranscriptedStoragePreferences.removeEmptyCreatedCaptureLibraryFolders(missing, root: cancelledRoot)
        assertFalse(fm.fileExists(atPath: cancelledRoot.path), "empty folders from cancelled switch should be removed")
    }

    runSuite("TranscriptedMCPDirectoriesManifest — round-trips at 0600, skips redundant rewrites, and upgrades pre-Writing manifests") {
        let fm = FileManager.default
        let library = fixtureRoot.appendingPathComponent("ManifestLibrary", isDirectory: true)
        let manifestURL = tempRoot.appendingPathComponent("manifest/mcp-directories.json", isDirectory: false)
        try? fm.createDirectory(at: library, withIntermediateDirectories: true)

        let firstDate = Date(timeIntervalSince1970: 1_750_000_000)
        try? fm.writeTranscriptedMCPDirectoriesManifestIfNeeded(
            captureLibraryURL: library,
            manifestURL: manifestURL,
            updatedAt: firstDate
        )
        assertEqual(lstatMode(manifestURL.path), 0o600, "manifest must be owner-only 0600")
        let decoded = (try? Data(contentsOf: manifestURL)).flatMap {
            try? JSONDecoder().decode(TranscriptedMCPDirectoriesManifest.self, from: $0)
        }
        assertEqual(decoded?.version, 1)
        assertEqual(decoded?.captureLibraryDirectory, library.standardizedFileURL.path)
        assertEqual(decoded?.meetingsDirectory, FileManager.meetingsDirectory(in: library).standardizedFileURL.path)
        assertEqual(decoded?.dictationsDirectory, FileManager.dictationsDirectory(in: library).standardizedFileURL.path)
        assertEqual(decoded?.writingDirectory, FileManager.writingDirectory(in: library).standardizedFileURL.path)

        let firstBytes = try? Data(contentsOf: manifestURL)
        try? fm.writeTranscriptedMCPDirectoriesManifestIfNeeded(
            captureLibraryURL: library,
            manifestURL: manifestURL,
            updatedAt: firstDate.addingTimeInterval(3_600)
        )
        assertEqual(try? Data(contentsOf: manifestURL), firstBytes, "matching manifest must not rewrite updatedAt")

        // Pre-Writing manifest (no writingDirectory key) decodes and upgrades cleanly.
        let legacyJSON = """
        {
          "captureLibraryDirectory": "\(library.standardizedFileURL.path)",
          "dictationsDirectory": "\(FileManager.dictationsDirectory(in: library).standardizedFileURL.path)",
          "meetingsDirectory": "\(FileManager.meetingsDirectory(in: library).standardizedFileURL.path)",
          "updatedAt": "2026-01-01T00:00:00Z",
          "version": 1
        }
        """
        try? Data(legacyJSON.utf8).write(to: manifestURL, options: [.atomic])
        try? fm.writeTranscriptedMCPDirectoriesManifestIfNeeded(
            captureLibraryURL: library,
            manifestURL: manifestURL,
            updatedAt: firstDate.addingTimeInterval(7_200)
        )
        let upgraded = (try? Data(contentsOf: manifestURL)).flatMap {
            try? JSONDecoder().decode(TranscriptedMCPDirectoriesManifest.self, from: $0)
        }
        assertEqual(
            upgraded?.writingDirectory,
            FileManager.writingDirectory(in: library).standardizedFileURL.path,
            "pre-Writing manifest should be upgraded with writingDirectory"
        )
    }

    runSuite("LegacyCompanionDirectoryCleanup — removes owned companion dir and refuses symlinks or library overlap") {
        let fm = FileManager.default
        let suiteName = "LegacyCompanionCleanupTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let appSupport = tempRoot.appendingPathComponent("CompanionRoot/Transcripted", isDirectory: true)
        let outside = tempRoot.appendingPathComponent("CompanionRoot/Outside", isDirectory: true)
        let outsideFile = outside.appendingPathComponent("keep.txt")
        let companion = appSupport.appendingPathComponent("companion", isDirectory: true)
        try? fm.createDirectory(at: appSupport, withIntermediateDirectories: true)
        try? fm.createDirectory(at: outside, withIntermediateDirectories: true)
        fm.createFile(atPath: outsideFile.path, contents: Data("keep".utf8))

        // Symlinked companion target is refused.
        try? fm.createSymbolicLink(atPath: companion.path, withDestinationPath: outside.path)
        assertEqual(
            LegacyCompanionDirectoryCleanup.runOnceIfNeeded(appSupportRoot: appSupport, userDefaults: defaults),
            .refused("symlinked_target")
        )
        assertTrue(fm.fileExists(atPath: outsideFile.path))
        try? fm.removeItem(at: companion)

        // Real companion dir overlapping configured (even unmounted) capture library is refused.
        let keepCapture = companion.appendingPathComponent("meetings/keep.md")
        try? fm.createDirectory(at: keepCapture.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(atPath: keepCapture.path, contents: Data("keep".utf8))
        defaults.set(companion.appendingPathComponent("offline/lib").path, forKey: TranscriptedStoragePreferences.captureLibraryLocationKey)
        assertEqual(
            LegacyCompanionDirectoryCleanup.runOnceIfNeeded(appSupportRoot: appSupport, userDefaults: defaults),
            .refused("overlaps_capture_library")
        )
        assertTrue(fm.fileExists(atPath: keepCapture.path))

        // Once unrelated, owned companion/ is removed once and marked complete.
        defaults.removeObject(forKey: TranscriptedStoragePreferences.captureLibraryLocationKey)
        assertEqual(
            LegacyCompanionDirectoryCleanup.runOnceIfNeeded(appSupportRoot: appSupport, userDefaults: defaults),
            .removed
        )
        assertFalse(fm.fileExists(atPath: companion.path))
        assertEqual(
            LegacyCompanionDirectoryCleanup.runOnceIfNeeded(appSupportRoot: appSupport, userDefaults: defaults),
            .alreadyCompleted
        )
    }

    runSuite("TranscriptedStoragePaths — real user MCP manifest remained untouched") {
        assertEqual(fingerprint(of: realManifestURL), realManifestBefore, "real mcp-directories.json must never be modified by tests")
    }
}
