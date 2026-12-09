import Foundation

func testHomeScanWarningPolicy() {
    let fm = FileManager.default
    let fixtureParent = fm.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL

    func temporaryRoot() -> URL {
        let root = fixtureParent.appendingPathComponent("home-scan-warning-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    func removeOwnedRoot(_ root: URL) {
        let canonical = root.resolvingSymlinksInPath().standardizedFileURL
        let prefix = "home-scan-warning-"
        let name = canonical.lastPathComponent
        guard canonical == root.standardizedFileURL,
              canonical.deletingLastPathComponent() == fixtureParent,
              name.hasPrefix(prefix),
              UUID(uuidString: String(name.dropFirst(prefix.count))) != nil else {
            assertTrue(false, "refusing to remove a fixture outside its owned temporary root")
            return
        }
        do { try fm.removeItem(at: canonical) }
        catch { assertTrue(false, "could not remove the owned scan-warning fixture") }
    }

    runSuite("HomeScanWarningPolicy stays silent for ok and missing-folder states") {
        assertNil(
            HomeScanWarningPolicy.card(for: .ok),
            "a healthy folder must not raise a warning card"
        )
        assertNil(
            HomeScanWarningPolicy.card(for: .missingFolder),
            "a not-yet-created folder is the normal empty state and must not warn"
        )
    }

    runSuite("HomeScanWarningPolicy surfaces a named retry/reveal card for a damaged path") {
        let dir = temporaryRoot()
        defer { removeOwnedRoot(dir) }
        let filePath = dir.appendingPathComponent("meetings", isDirectory: false)
        fm.createFile(atPath: filePath.path, contents: Data("not a directory".utf8))

        let diagnosis = RecentMeetingsScanner.loadRecentWithDiagnosis(
            limit: 10, directory: filePath, cache: nil
        ).diagnosis
        let card = HomeScanWarningPolicy.card(for: diagnosis)
        assertNotNil(card, "a damaged path should produce a warning card")
        guard let card else { return }

        assertFalse(card.title.isEmpty, "the card must name the issue with a non-empty title")
        assertFalse(card.detail.isEmpty, "the card must explain the damaged path")
        assertEqual(card.retryTitle, "Try again", "the card must keep a clear Try again target")
        assertEqual(card.revealTitle, "Show in Finder", "the card must keep a Show-in-Finder target")
    }

    runSuite("The capture scan returns its warning alongside rows without a second diagnosis") {
        let root = temporaryRoot()
        defer { removeOwnedRoot(root) }
        let missing = root.appendingPathComponent("missing", isDirectory: true)
        let damaged = root.appendingPathComponent("file", isDirectory: false)
        fm.createFile(atPath: damaged.path, contents: Data("not a folder".utf8))
        for (directory, expected) in [
            (root, RecentMeetingsScanDiagnosis.ok),
            (missing, .missingFolder),
            (damaged, .damagedPath(reason: .notADirectory)),
        ] {
            let result = RecentMeetingsScanner.loadRecentWithDiagnosis(limit: 10, directory: directory, cache: nil)
            assertEqual(result.diagnosis, expected)
            assertTrue(result.items.isEmpty)
        }
    }

}
