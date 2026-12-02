import Foundation

/// Cancellation removes only a pending waiter. Once handed off, the caller owns
/// the reserved inference slot and must release it even if cancellation wins.
@MainActor
final class ASRInferenceWaiterQueue {
    enum Priority {
        case standard
        case foregroundDictation
    }

    private struct Waiter {
        let id: UUID
        let priority: Priority
        let continuation: CheckedContinuation<UUID?, Error>
        var wasBypassed = false
    }
    private var waiters: [Waiter] = []
    var count: Int { waiters.count }
    var isEmpty: Bool { waiters.isEmpty }

    func wait(priority: Priority = .standard) async throws {
        let id = UUID()
        let bypassedID = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UUID?, Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters.append(Waiter(id: id, priority: priority, continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor in self.cancel(id: id) }
        }
        // A cancelled caller still owns its reserved handoff until it releases
        // the slot, but it has not used the background waiter's priority turn.
        if !Task.isCancelled, let bypassedID, waiters.first?.id == bypassedID {
            waiters[0].wasBypassed = true
        }
    }

    /// The caller reserves the handoff before calling this method. Preserve FIFO
    /// within each priority and let dictation bypass the head only once.
    func resumeFirst() {
        guard let first = waiters.first else { return }
        if first.priority == .standard, !first.wasBypassed,
           let dictationIndex = waiters.firstIndex(where: { $0.priority == .foregroundDictation }) {
            waiters.remove(at: dictationIndex).continuation.resume(returning: first.id)
        } else {
            waiters.removeFirst().continuation.resume(returning: nil)
        }
    }

    private func cancel(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}
