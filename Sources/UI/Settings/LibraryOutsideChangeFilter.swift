import Darwin
import Foundation
import os

extension Notification.Name {
    /// The app changed the capture library itself (a meeting save, rename,
    /// delete or restore) and is re-reading it. The folder watch counts what
    /// the folders hold now as already heard. Carries nothing.
    static let captureLibraryChangedByApp = Notification.Name("Transcripted.CaptureLibraryChangedByApp")
}

/// The folder watch also hears the app's own writes: a dictation save renames
/// its day file into dictations/, a meeting save or rename lands in meetings/.
/// Those already re-read the library, so treating them as outside changes
/// cost a second header-count read and a forced list reload per save.
///
/// This tells the two apart by what the folders hold. Each app change takes a
/// listing of the watched folders (entry names, inodes, sizes and modification
/// times; never file contents), and a settled burst counts as outside only
/// when the folders no longer match the last listing. Listings run on this
/// actor, never on the main actor.
actor LibraryOutsideChangeFilter {
    /// What the app posts when it changes the library itself.
    static let appChangeNotifications: [Notification.Name] = [
        .dictationTranscriptDidSave, .meetingCaptureArtifactsDidChange, .captureLibraryChangedByApp
    ]

    private let folders: [URL]
    private var accounted: LibraryFolderListing?
    /// App changes noted so far; bumped synchronously by the poster, so a
    /// burst judged after the post always sees it.
    private let requested = OSAllocatedUnfairLock(initialState: 0)
    private var absorbed = 0

    init(folders: [URL]) {
        self.folders = folders
    }

    /// The app changed the library. Callable from any thread and does no
    /// disk I/O itself: the listing runs on the actor, and at the latest
    /// before the next burst is judged.
    nonisolated func noteAppChange() {
        requested.withLock { $0 += 1 }
        Task { await self.absorbAppChanges() }
    }

    /// The starting point, before the watch arms.
    func takeStartingListing() {
        accounted = LibraryFolderListing(folders: folders)
    }

    /// One settled burst: true when the folders changed beyond what the app
    /// already accounted for. A file from outside that lands in the same
    /// moment as an app save is covered by the app's own read.
    func burstCameFromOutside() -> Bool {
        absorbAppChanges()
        let now = LibraryFolderListing(folders: folders)
        defer { accounted = now }
        return now != accounted
    }

    private func absorbAppChanges() {
        let count = requested.withLock { $0 }
        guard count != absorbed else { return }
        absorbed = count
        accounted = LibraryFolderListing(folders: folders)
    }

    /// Watches `folders` until the calling task is cancelled. `onBurst` runs
    /// once per settled burst, saying whether it came from outside the app.
    @MainActor
    static func watch(
        folders: [URL],
        within root: URL,
        notificationCenter: NotificationCenter = .default,
        settleInterval: TimeInterval = LibraryFolderWatcher.settleInterval,
        onBurst: @MainActor (_ fromOutside: Bool) -> Void
    ) async {
        let filter = LibraryOutsideChangeFilter(folders: folders)
        let observers = appChangeNotifications.map { name in
            notificationCenter.addObserver(forName: name, object: nil, queue: nil) { _ in
                filter.noteAppChange()
            }
        }
        defer { for observer in observers { notificationCenter.removeObserver(observer) } }
        // Listed before arming: a change after the listing is either heard
        // and differs, or lands before the watch exists (as before).
        await filter.takeStartingListing()
        for await _ in LibraryFolderWatcher.changes(in: folders, within: root, settleInterval: settleInterval) {
            onBurst(await filter.burstCameFromOutside())
        }
    }
}

/// The watched folders' entries, by name: enough to tell an entry added,
/// removed, replaced (new inode) or rewritten (size or time). Folders inside
/// are compared by inode only; the watch doesn't hear changes inside them.
struct LibraryFolderListing: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        let inode: UInt64
        let size: Int64
        let modifiedNanoseconds: Int64
    }

    /// One per folder, in order; nil when the folder doesn't exist.
    let folders: [[String: Entry]?]

    init(folders urls: [URL]) {
        folders = urls.map(Self.entries(in:))
    }

    private static func entries(in folder: URL) -> [String: Entry]? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
        var entries: [String: Entry] = [:]
        entries.reserveCapacity(names.count)
        for name in names {
            var info = stat()
            guard lstat(folder.appendingPathComponent(name).path, &info) == 0 else { continue }
            let isFolder = (info.st_mode & S_IFMT) == S_IFDIR
            let modified = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
            entries[name] = Entry(
                inode: UInt64(info.st_ino),
                size: isFolder ? 0 : Int64(info.st_size),
                modifiedNanoseconds: isFolder ? 0 : modified
            )
        }
        return entries
    }
}
