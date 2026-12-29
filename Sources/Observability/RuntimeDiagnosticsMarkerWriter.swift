import Foundation
import Synchronization

/// Session updates and heartbeats use `submit`: while one save runs, only
/// the latest pending snapshot waits. Launch and clean shutdown use
/// `writeNow` on the same serial queue so no older save can land afterward.
final class RuntimeDiagnosticsMarkerWriter: Sendable {
    typealias Save = @Sendable (RuntimeDiagnosticsMarker, URL) -> Void

    private let queue = DispatchQueue(label: "app.runtime-diagnostics-marker", qos: .userInitiated)
    private let pending = Mutex<RuntimeDiagnosticsMarker?>(nil)
    private let url: URL
    private let save: Save

    init(url: URL, save: @escaping Save) {
        self.url = url
        self.save = save
    }

    /// Queue a snapshot. Returns without waiting for disk.
    func submit(_ snapshot: RuntimeDiagnosticsMarker) {
        let slotWasEmpty = pending.withLock { slot -> Bool in
            let wasEmpty = slot == nil
            slot = snapshot
            return wasEmpty
        }
        guard slotWasEmpty else { return }
        queue.async { [self] in
            guard let latest = pending.withLock({ slot -> RuntimeDiagnosticsMarker? in
                let value = slot
                slot = nil
                return value
            }) else { return }
            save(latest, url)
        }
    }

    /// Write a snapshot before returning, after any queued write, and
    /// discard any snapshot still waiting (it's older than this one).
    func writeNow(_ snapshot: RuntimeDiagnosticsMarker) {
        queue.sync {
            pending.withLock { $0 = nil }
            save(snapshot, url)
        }
    }
}
