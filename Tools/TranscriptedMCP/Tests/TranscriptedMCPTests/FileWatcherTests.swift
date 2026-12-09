import XCTest
@testable import transcripted_mcp

final class FileWatcherTests: XCTestCase {
    func testExistingFilesDoNotTriggerAnotherReconcileOnFirstScan() throws {
        let root = makeTempDir()
        defer { removeTempDir(root) }
        try writeFixture(makeFixtureJSON(), filename: "existing", to: root)
        var changes = 0
        var ticks = 0
        let watcher = FileWatcher(directory: root, onPeriodicTick: { ticks += 1 }) { changes += 1 }
        watcher.scanForChanges()
        watcher.tickOnQueue()
        XCTAssertEqual(changes, 0, "an unchanged startup snapshot is already covered by initial indexing")
        XCTAssertEqual(ticks, 1, "quiet ticks must still retry pending semantic work")
    }

    func testChangesBetweenSnapshotAndStartupAreNotLost() throws {
        let root = makeTempDir()
        defer { removeTempDir(root) }
        let file = root.appendingPathComponent("existing.md")
        try writeFixture(makeFixtureJSON(), filename: "existing", to: root)
        let initialDate = try XCTUnwrap(file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        var changes = 0
        let watcher = FileWatcher(directory: root) { changes += 1 }

        // This can happen while the initial index pass is still running.
        try FileManager.default.setAttributes([.modificationDate: initialDate.addingTimeInterval(5)], ofItemAtPath: file.path)
        watcher.scanForChanges()
        XCTAssertEqual(changes, 1)
        watcher.scanForChanges()
        XCTAssertEqual(changes, 1, "unchanged scans must not repeat the catch-up reconcile")
        try FileManager.default.removeItem(at: file)
        watcher.scanForChanges()
        XCTAssertEqual(changes, 2, "deletions still reconcile")
        try writeFixture(makeFixtureJSON(), filename: "new", to: root)
        watcher.scanForChanges()
        XCTAssertEqual(changes, 3, "new files still reconcile")
    }

    func testFolderCreatedAfterStartGetsWatcherOnNextTick() throws {
        let root = makeTempDir()
        defer { removeTempDir(root) }
        let folder = root.appendingPathComponent("writing", isDirectory: true)
        let changed = expectation(description: "a write in the late folder reconciles without another tick")
        changed.assertForOverFulfill = false
        let watcher = FileWatcher(directory: folder) { changed.fulfill() }
        watcher.start()
        defer { watcher.stop() }
        watcher.waitForQueuedWork()

        // The app creates the folder after the helper started.
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        watcher.tickOnQueue()
        try writeFixture(makeFixtureJSON(), filename: "new", to: folder)

        wait(for: [changed], timeout: 30)
    }

    func testWatcherStoppedFromItsOwnTickStaysStopped() throws {
        let root = makeTempDir()
        defer { removeTempDir(root) }
        var changes = 0
        var ticks = 0
        var watcher: FileWatcher?
        // A library switch stops every watcher, including the one whose tick
        // noticed the switch.
        watcher = FileWatcher(directory: root, onPeriodicTick: {
            ticks += 1
            watcher?.stop()
        }) { changes += 1 }
        let started = try XCTUnwrap(watcher)
        started.start()
        started.waitForQueuedWork()

        started.tickOnQueue()
        started.waitForQueuedWork()
        XCTAssertEqual(ticks, 1)

        try writeFixture(makeFixtureJSON(), filename: "after-stop", to: root)
        started.tickOnQueue()
        XCTAssertEqual(ticks, 1, "a stopped watcher must not tick again")
        XCTAssertEqual(changes, 0, "a stopped watcher must not reconcile a folder it no longer owns")
        watcher = nil
    }
}
