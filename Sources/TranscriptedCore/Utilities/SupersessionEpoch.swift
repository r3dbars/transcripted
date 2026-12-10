import Foundation

/// A pure, allocation-free "has this async completion been superseded?" counter:
/// bump (`begin`/`invalidate`), capture (`snapshot`), compare (`isCurrent`).
/// It carries no isolation of its own; the host serializes access. All arithmetic
/// uses `&+`, so the counter wraps rather than traps on overflow.
public struct SupersessionEpoch: Equatable, Sendable {
    /// An opaque, comparable point-in-time reading of a `SupersessionEpoch`.
    ///
    /// Tokens can only be produced by their owning `SupersessionEpoch` (via
    /// `begin()`, `snapshot()`, or `predictedNext()`), which keeps arbitrary code
    /// from constructing a token that happens to compare equal by accident.
    ///
    /// `rawValue` is exposed read-only for logging.
    public struct Token: Equatable, Sendable {
        public let rawValue: UInt64

        fileprivate init(rawValue: UInt64) {
            self.rawValue = rawValue
        }
    }

    /// The epoch's current token. Starts at the zero generation, matching every
    /// migrated raw-counter field's `= 0` initial value.
    public private(set) var current: Token

    public init() {
        current = Token(rawValue: 0)
    }

    /// Starts a new epoch that the caller now owns, and returns the token that
    /// proves ownership. Use this at the top of an operation that is about to
    /// kick off async work whose eventual completion must be checked against
    /// staleness (the bump-then-capture half of the `begin`/`finishIfCurrent`
    /// pair).
    @discardableResult
    public mutating func begin() -> Token {
        current = Token(rawValue: current.rawValue &+ 1)
        return current
    }

    /// Reads the current token without claiming ownership of a new epoch. Use
    /// this to capture "the epoch as of right now" purely for a later
    /// comparison, when the capturing call site did not itself start a new unit
    /// of work (the observe-then-verify half of the `snapshot`/`isCurrent` pair).
    public func snapshot() -> Token {
        current
    }

    /// Pure, repeatable check: is `t` still the live token? Never mutates, and
    /// may be called any number of times against the same captured token across
    /// several suspension points within one logical unit of work.
    public func isCurrent(_ t: Token) -> Bool {
        t == current
    }

    /// Bumps the epoch with no particular new owner — the "something reset, or
    /// is starting fresh, and every previously-issued token is now stale" move.
    /// Use this for cleanup/cancel/reset paths that exist purely to fence out
    /// whatever was previously in flight, not to hand out a new token to
    /// anything in particular.
    public mutating func invalidate() {
        current = Token(rawValue: current.rawValue &+ 1)
    }

    /// Compares `t` against the current token **without bumping**. Returns
    /// `true` when the caller's owned unit of work (previously started with
    /// `begin()`) is still current and is therefore allowed to publish its
    /// result. The epoch stays open afterward — this is a terminal check for
    /// the caller's own attempt, not a reset for everyone else.
    @discardableResult
    public mutating func finishIfCurrent(_ t: Token) -> Bool {
        t == current
    }

    /// Compares `t` against the current token **and bumps it** when they match.
    /// Use this for a terminal outcome that must also fence out every other
    /// holder of the current token — e.g. a timeout that "wins" a race and needs
    /// to guarantee the original attempt can no longer publish a late result.
    /// Returns `false` (without bumping) when `t` is already stale.
    @discardableResult
    public mutating func supersedeIfCurrent(_ t: Token) -> Bool {
        guard t == current else { return false }
        current = Token(rawValue: current.rawValue &+ 1)
        return true
    }

    /// Predicts the token a future `begin()` (or equivalent bump) is about to
    /// mint, **without** bumping the epoch now. Exists for call sites that must
    /// pre-register the generation an imminent synchronous operation is about to
    /// produce, before that operation itself performs the bump (see
    /// `MeetingCaptureBridge.stopAndAwaitFiles`, which is not migrated onto this
    /// type but is the pattern this operation names).
    ///
    /// - Warning: The prediction is only valid until the next call that mutates
    ///   this epoch. Do not hold a `predictedNext()` result across a suspension
    ///   point, or across any code that might itself call `begin()`,
    ///   `invalidate()`, or `supersedeIfCurrent(_:)` — doing so silently
    ///   invalidates the prediction and reintroduces the exact staleness bug
    ///   this type exists to prevent.
    public func predictedNext() -> Token {
        Token(rawValue: current.rawValue &+ 1)
    }
}

/// A single-slot claim check keyed by a `SupersessionEpoch.Token`.
///
/// Pairs naturally with `SupersessionEpoch` for the common "stash a payload that
/// only the owner of a given generation may later retrieve" shape — e.g. a
/// pending continuation, a callback, or a piece of async-attempt state that must
/// not be handed to a caller holding a stale token.
public struct ClaimSlot<Payload> {
    private var entry: (token: SupersessionEpoch.Token, payload: Payload)?

    public init() {}

    /// Installs `payload` under `token`, unconditionally displacing whatever was
    /// previously stored (regardless of which token owned it). Returns the
    /// displaced payload, if any, so the caller can decide how to handle it
    /// (e.g. resume a displaced continuation with a cancellation error).
    @discardableResult
    public mutating func install(_ payload: Payload, ownedBy token: SupersessionEpoch.Token) -> Payload? {
        let displaced = entry?.payload
        entry = (token, payload)
        return displaced
    }

    /// Removes and returns whatever is stored, regardless of which token owns
    /// it. Use for unconditional teardown paths (e.g. host shutdown) that must
    /// clear the slot no matter what.
    @discardableResult
    public mutating func clear() -> Payload? {
        defer { entry = nil }
        return entry?.payload
    }

    /// Clears the slot only if it is currently owned by `token`. Returns
    /// whether anything was cleared.
    @discardableResult
    public mutating func clearIfOwned(by token: SupersessionEpoch.Token) -> Bool {
        guard let entry, entry.token == token else { return false }
        self.entry = nil
        return true
    }
}

extension ClaimSlot: Sendable where Payload: Sendable {}
