import Foundation

/// When the dictation preview's idle wait re-checks on its own.
///
/// The wait mostly wakes on the router's published state, but two parts of
/// "the dictation model is loaded and free" aren't published: the recording
/// lease and the foreground warmup lease (which can also point at a Cohere
/// variant other than the selected one). A post-stop model wait can hold a
/// lease for two minutes and let go without publishing anything.
///
/// So the backstop runs only while a lease is held: quickly at first, then
/// at a slow steady pace, and it stops the moment nothing is held. With no
/// lease, every change that matters is published, so an unloaded model
/// (offline, a failed load, a lazy warmup) costs no wakeups at all. The
/// waiter re-arms it on its next published wake if a lease shows up.
enum LiveDictationIdleBackstop {
    static let initialDelays: [Duration] = [.seconds(2), .seconds(5)]
    /// Bounds how late the preview notices a released lease.
    static let steadyInterval: Duration = .seconds(10)

    static func delay(beforeCheck index: Int) -> Duration {
        index < initialDelays.count ? initialDelays[index] : steadyInterval
    }

    /// Calls `wake` on the schedule while `isHolding` says a lease is held,
    /// and returns once it isn't (or on cancellation). It wakes once more on
    /// the way out unless cancelled. `sleep`, `isCancelled`
    /// and `isHolding` are injected so tests drive it on a virtual clock.
    /// Runs on the caller's actor, so `isHolding` reads the router's state
    /// there, and the caller sees "done" in the same turn `run` returns.
    static func run(
        isolation: isolated (any Actor)? = #isolation,
        sleep: (Duration) async -> Void,
        isCancelled: () -> Bool,
        isHolding: () -> Bool,
        wake: () -> Void
    ) async {
        var index = 0
        while !isCancelled(), isHolding() {
            await sleep(delay(beforeCheck: index))
            guard !isCancelled() else { return }
            wake()
            index += 1
        }
        // One last wake when it ended because nothing is held (not because
        // it was cancelled). The lease can be let go before the first turn
        // of this task, after the waiter parked and with nothing published;
        // without this the waiter would never look again.
        if !isCancelled() { wake() }
    }
}
