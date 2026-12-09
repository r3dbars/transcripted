import Foundation
import Synchronization

/// Per-variant "someone wants this Cohere model" counters. Picking a
/// variant, claiming it for a job, or asking it to load bumps its counter
/// synchronously on the caller's thread. A removal reads the counter when it
/// decides the variant is unused and deletes only if it hasn't moved by the
/// time the engine gets to it, so a variant picked again while the removal
/// waited behind other engine work keeps its files.
final class CohereUseEpochs: Sendable {
    private let epochs = Mutex<[CohereModelVariant: UInt64]>([:])

    func noteUse(of variant: CohereModelVariant) {
        epochs.withLock { $0[variant, default: 0] &+= 1 }
    }

    func epoch(of variant: CohereModelVariant) -> UInt64 {
        epochs.withLock { $0[variant, default: 0] }
    }

    /// Whether a removal decided at `expected` may still go ahead.
    func isUnchanged(_ variant: CohereModelVariant, since expected: UInt64) -> Bool {
        epoch(of: variant) == expected
    }
}
