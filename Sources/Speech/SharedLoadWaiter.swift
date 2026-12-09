import Foundation

/// Waits for a load that other callers share, without tying the load to this
/// caller. A cancelled caller (a timed-out meeting start, say) returns at
/// once, so whatever lease it holds is released, while the load carries on
/// for everyone else. `await task.value` alone would keep the caller, and its
/// lease, until a multi-gigabyte download finished.
@MainActor
final class SharedLoadWaiter {
    private var continuation: CheckedContinuation<Void, Never>?

    static func wait(for task: Task<Void, Never>) async {
        let waiter = SharedLoadWaiter()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiter.continuation = continuation
                guard !Task.isCancelled else {
                    waiter.finish()
                    return
                }
                Task { @MainActor in
                    await task.value
                    waiter.finish()
                }
            }
        } onCancel: {
            Task { @MainActor in waiter.finish() }
        }
    }

    private func finish() {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume()
    }
}
