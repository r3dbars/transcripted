import Foundation

extension MeaningSearch {
    /// What one query got: a vector, a failure (meaning search is paused),
    /// or no turn because too many other searches were already waiting.
    enum QueryOutcome { case vector([Float]), failed, busy }

    /// Searches waiting for the query that is with the embedder.
    var queriesWaiting: Int { queryGate.waitingCount }

    /// The query's vector, or nil when `query` got none.
    func queryVector(_ text: String) -> [Float]? {
        if case .vector(let vector) = query(text) { return vector }
        return nil
    }
}

/// Lets one meaning query reach the embedder at a time. A search that
/// arrives while one runs waits its turn instead of being refused: agents
/// often send several searches at once, and refusing them looked like the
/// embedder failing. At most `maxWaiting` wait, so blocked callers stay
/// bounded; each turn ends within the query timeout (the caller either gets
/// an answer or gives up on the query), so the wait is bounded too.
///
/// A query the caller gave up on but the embedder is still running is
/// "abandoned": the gate stays shut until it ends, and the callers waiting
/// behind it are woken to give up as well (the caller that gave up has
/// already paused meaning search).
final class MeaningQueryGate: @unchecked Sendable {
    enum Entry: Equatable {
        /// The caller holds the gate and must end its turn with `release()`
        /// or `abandon()`.
        case go
        /// Too many searches are already waiting, or the wait ran out: not a
        /// failure of the embedder.
        case busy
        /// A query given up on is still running.
        case abandoned
    }

    let maxWaiting: Int
    /// The longest one turn can take (the query timeout). A search waits at
    /// most one turn per place in the queue; past that it is `busy`.
    let longestTurn: TimeInterval
    private let condition = NSCondition()
    private var running = false
    private var abandoned = false
    private var embedderDone = false
    private var waiting = 0

    init(maxWaiting: Int, longestTurn: TimeInterval) {
        self.maxWaiting = max(0, maxWaiting)
        self.longestTurn = max(0, longestTurn)
    }

    /// Searches waiting for their turn.
    var waitingCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return waiting
    }

    /// Waits for the turn: `go` once no query runs.
    func enter() -> Entry {
        let deadline = Date().addingTimeInterval(longestTurn * Double(maxWaiting + 1))
        condition.lock()
        defer { condition.unlock() }
        if running {
            if abandoned { return .abandoned }
            guard waiting < maxWaiting else { return .busy }
            waiting += 1
            defer { waiting -= 1 }
            while running, !abandoned {
                guard condition.wait(until: deadline) else { break }
            }
            if running { return abandoned ? .abandoned : .busy }
        }
        running = true
        abandoned = false
        embedderDone = false
        return .go
    }

    /// The embedder call returned (or threw). Opens the gate only when the
    /// caller already gave up on it; otherwise the caller opens it once it
    /// has handled the answer, so a waiting search sees any pause it set.
    func embedderReturned() {
        condition.lock()
        defer { condition.unlock() }
        embedderDone = true
        if abandoned { open() }
    }

    /// The caller handled the answer: the next search may go.
    func release() {
        condition.lock()
        defer { condition.unlock() }
        open()
    }

    /// The caller stopped waiting for the answer. The gate stays shut until
    /// the embedder call ends; waiting searches give up now.
    func abandon() {
        condition.lock()
        defer { condition.unlock() }
        if embedderDone {
            open()
        } else {
            abandoned = true
            condition.broadcast()
        }
    }

    private func open() {
        running = false
        abandoned = false
        condition.broadcast()
    }
}
