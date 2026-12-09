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
/// down onto the folder once it appears.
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
            cancelSources()
            var watched = Set<String>()
            for folder in folders {
                let target = nearestExistingAncestor(of: folder)
                // Two folders can resolve to the same ancestor; one fd is enough.
                guard watched.insert(target.path).inserted, let source = makeSource(for: target) else { continue }
                sources.append(source)
            }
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

        private func makeSource(for url: URL) -> DispatchSourceFileSystemObject? {
            let fd = open(url.path, O_EVTONLY | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .extend, .delete, .rename, .link],
                queue: queue
            )
            source.setEventHandler { [weak self] in self?.noteEvent() }
            source.setCancelHandler { close(fd) }
            source.resume()
            return source
        }

        private func noteEvent() {
            guard !stopped else { return }
            pending?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self, !self.stopped else { return }
                // The folder may have appeared, moved or been replaced.
                self.rearm()
                self.onChange()
            }
            pending = item
            queue.asyncAfter(deadline: .now() + settleInterval, execute: item)
        }
    }
}
