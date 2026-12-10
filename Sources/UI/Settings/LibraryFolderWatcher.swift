import Darwin
import Foundation

/// Notices files added to or removed from the meetings folder by something
/// other than the app (an archive extracted into the library, a sync client,
/// a drag in Finder). The app's own saves already post notifications; these
/// changes post nothing, so the header counts and Stats stayed on whatever
/// they last read until the next relaunch.
///
/// Costs nothing while the folder is quiet: one kernel vnode source, no
/// polling, no disk reads. A burst of events (an extraction writes hundreds
/// of files) comes out as one value after the folder has been still for
/// `settleInterval`. When a folder doesn't exist (yet), the nearest existing
/// ancestor inside the library root is watched instead, and the watch moves
/// down onto the folder once it appears. The root itself is watched too, so
/// the watch follows the library path when the root is deleted, moved aside
/// or its volume goes away, and picks the library back up when it returns.
enum LibraryFolderWatcher {
    static let settleInterval: TimeInterval = 0.5

    /// One value per settled burst of changes. Ends when the consumer stops
    /// iterating; the descriptors close with it.
    static func changes(
        in folders: [URL], within root: URL, settleInterval: TimeInterval = settleInterval
    ) -> AsyncStream<Void> {
        AsyncStream(Void.self, bufferingPolicy: .bufferingNewest(1)) { continuation in
            let watch = Watch(folders: folders, root: root, settleInterval: settleInterval) { continuation.yield(()) }
            watch.arm()
            continuation.onTermination = { _ in watch.stop() }
        }
    }

    private final class Watch: @unchecked Sendable {
        private let folders: [URL]
        private let root: URL
        private let settleInterval: TimeInterval
        private let onChange: @Sendable () -> Void
        private let queue = DispatchQueue(label: "app.transcripted.library-folder-watch", qos: .utility)
        // All state below is touched only on `queue`.
        private var sources: [DispatchSourceFileSystemObject] = []
        private var pending: DispatchWorkItem?
        private var stopped = false
        /// Whether the last arm found the library root on disk.
        private var rootPresent = true

        init(folders: [URL], root: URL, settleInterval: TimeInterval, onChange: @escaping @Sendable () -> Void) {
            self.folders = folders
            self.root = root.standardizedFileURL
            self.settleInterval = settleInterval
            self.onChange = onChange
        }

        func arm() { queue.async { self.rearm() } }

        func stop() {
            queue.async {
                self.stopped = true
                self.pending?.cancel()
                self.cancelSources()
            }
        }

        private func cancelSources() {
            for source in sources { source.cancel() }
            sources = []
        }

        private func rearm() {
            guard !stopped else { return }
            // A folder can appear or vanish between choosing what to watch and
            // opening it. An event from before the descriptor exists is never
            // delivered, so check again once the sources are open and redo the
            // pick if the answer moved. Without this the watch could end up on
            // nothing at all (the folder vanished before `open`) or stay on an
            // ancestor after the folder came back.
            for _ in 0..<8 {
                cancelSources()
                let targets = pickTargets()
                for target in targets {
                    if let source = makeSource(for: target) { sources.append(source) }
                }
                if pickTargets() == targets, sources.count == targets.count { return }
            }
            // Still churning after several tries: look again after a settle.
            noteEvent()
        }

        private struct Target: Equatable {
            let path: String
            /// False for the root when it is watched only for going away.
            let contents: Bool
        }

        private func pickTargets() -> [Target] {
            rootPresent = FileManager.default.fileExists(atPath: root.path)
            guard rootPresent else {
                // The library itself is gone (deleted, moved aside, volume
                // unmounted). Watch the closest folder above it that still
                // exists, so the watch hears the root come back.
                return [Target(path: nearestExistingParent(of: root).path, contents: true)]
            }
            var watched: [Target] = []
            for folder in folders {
                let target = Target(path: nearestExistingAncestor(of: folder).path, contents: true)
                // Two folders can resolve to the same ancestor; one fd is enough.
                if !watched.contains(target) { watched.append(target) }
            }
            // The folder descriptors follow their vnodes, so a root that is
            // deleted or moved aside would leave them on the old folders. Watch
            // the root for exactly that, without hearing every change inside it.
            if !watched.contains(where: { $0.path == root.path }) {
                watched.append(Target(path: root.path, contents: false))
            }
            return watched
        }

        /// The folder itself when it exists, else the closest parent that does,
        /// never above the library root (the root is the last resort).
        private func nearestExistingAncestor(of folder: URL) -> URL {
            var url = folder.standardizedFileURL
            while url.path != root.path, url.path.hasPrefix(root.path + "/"),
                  !FileManager.default.fileExists(atPath: url.path) {
                url = url.deletingLastPathComponent()
            }
            return url
        }

        /// The closest existing folder above `url`; `/` at worst.
        private func nearestExistingParent(of url: URL) -> URL {
            var parent = url.deletingLastPathComponent()
            while parent.path != "/", !FileManager.default.fileExists(atPath: parent.path) {
                parent = parent.deletingLastPathComponent()
            }
            return parent
        }

        private func makeSource(for target: Target) -> DispatchSourceFileSystemObject? {
            let fd = open(target.path, O_EVTONLY | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            // `.revoke` is the volume going away (an external drive ejected).
            let mask: DispatchSource.FileSystemEvent = target.contents
                ? [.write, .extend, .delete, .rename, .link, .revoke]
                : [.delete, .rename, .revoke]
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: mask, queue: queue)
            source.setEventHandler { [weak self, weak source] in
                guard let self else { return }
                if source?.data.contains(.revoke) == true { self.noteRevoke() } else { self.noteEvent() }
            }
            source.setCancelHandler { close(fd) }
            source.resume()
            return source
        }

        private func noteEvent() {
            guard !stopped else { return }
            pending?.cancel()
            let item = DispatchWorkItem { [weak self] in
                // The folder may have appeared, moved or been replaced.
                self?.rearmAndReport()
            }
            pending = item
            queue.asyncAfter(deadline: .now() + settleInterval, execute: item)
        }

        /// The volume under the watch is going away (an eject or unmount).
        /// Reopening descriptors on it would keep the unmount busy, so let go
        /// of everything and wait, a bounded number of settles, for the root
        /// path to disappear; then the watch moves above it like any missing
        /// root and hears the volume come back.
        private func noteRevoke(waitsLeft: Int = 10) {
            guard !stopped else { return }
            pending?.cancel()
            cancelSources()
            let item = DispatchWorkItem { [weak self] in
                guard let self, !self.stopped else { return }
                if waitsLeft > 0, FileManager.default.fileExists(atPath: self.root.path) {
                    self.noteRevoke(waitsLeft: waitsLeft - 1)
                } else {
                    self.rearmAndReport()
                }
            }
            pending = item
            queue.asyncAfter(deadline: .now() + settleInterval, execute: item)
        }

        private func rearmAndReport() {
            guard !stopped else { return }
            let rootWasPresent = rootPresent
            rearm()
            // While the root is missing, only the folder above it is heard;
            // its other traffic says nothing about the library.
            if rootWasPresent || rootPresent { onChange() }
        }
    }
}
