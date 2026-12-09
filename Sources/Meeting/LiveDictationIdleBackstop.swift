import Foundation

/// When the dictation preview's idle wait re-checks on its own.
///
/// The wait mostly wakes on the router's published state, but part of
/// "the dictation model is loaded and free" isn't published: the recording
/// lease and the foreground warmup lease, and a Cohere variant that isn't
/// the selected one. A post-stop model wait can hold a lease for two
/// minutes, so a backstop that gives up early can leave the preview stuck in
/// `preparing` for good. This one checks quickly at first, then keeps
/// checking at a slow, steady pace for as long as the wait lasts.
enum LiveDictationIdleBackstop {
    static let initialDelays: [Duration] = [.seconds(2), .seconds(5)]
    /// A re-check every this often costs nothing measurable, and bounds how
    /// late the preview notices an unpublished change.
    static let steadyInterval: Duration = .seconds(10)

    static func delay(beforeCheck index: Int) -> Duration {
        index < initialDelays.count ? initialDelays[index] : steadyInterval
    }

    /// Calls `wake` on the schedule until cancelled. It never runs out on its
    /// own; the waiter cancels it once it's done. `sleep` and `isCancelled`
    /// are injected so tests drive it on a virtual clock.
    static func run(
        sleep: (Duration) async -> Void,
        isCancelled: () -> Bool,
        wake: () -> Void
    ) async {
        var index = 0
        while !isCancelled() {
            await sleep(delay(beforeCheck: index))
            guard !isCancelled() else { return }
            wake()
            index += 1
        }
    }
}
