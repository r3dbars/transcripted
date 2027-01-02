// MicButtonTapCounter.swift
// Counts taps on a wireless mic's button. Pure: every time comes from the
// device's own event timestamps, so a busy Mac can't turn two taps into one.

import Foundation

/// One physical press can arrive as Volume Up, Volume Down, or both at once.
/// Only the first key down and the last key up are the button's edges.
struct MicButtonEdges {
    struct Key: Hashable {
        let device: UInt
        let usage: UInt32
    }

    private var held: Set<Key> = []

    /// True for the button going down, false for it coming up, nil for no change.
    mutating func update(_ key: Key, isDown: Bool) -> Bool? {
        let wasHeld = !held.isEmpty
        if isDown { held.insert(key) } else { held.remove(key) }
        let isHeld = !held.isEmpty
        return isHeld == wasHeld ? nil : isHeld
    }
}

/// Counts quick taps, up to the most that do anything. That many is known
/// right away; fewer is only known once no further tap came, so `deadline`
/// says when to call `expire`. Times are seconds on the system-uptime clock.
struct MicButtonTapCounter {
    /// How long after a press the next one still belongs to the same group.
    static let tapWindow: TimeInterval = 0.4
    /// Always leave this much after a slow release for the next press.
    static let minimumGapAfterRelease: TimeInterval = 0.14
    /// Held longer than this isn't a tap. DJI's two-second hold re-pairs the mic.
    static let maximumHold: TimeInterval = 0.7
    /// Down again this soon after coming up is one press with a bouncy contact.
    static let bounce: TimeInterval = 0.03
    /// A group this late (a stalled queue) is dropped. Return or ⌘Z must
    /// never land long after the taps that asked for it.
    static let staleAfter: TimeInterval = 1

    /// Reaching this many taps finishes the group.
    let mostTaps: MicButtonTaps
    /// When the current group is complete, or nil with none waiting.
    private(set) var deadline: TimeInterval?
    /// The button just went down for the first tap of a group.
    var isStartingGroup: Bool { downAt != nil && count == 0 }
    private var count = 0
    private var downAt: TimeInterval?
    private var lastDownAt: TimeInterval = 0
    private var lastReleaseAt: TimeInterval?
    private var quietUntil: TimeInterval = 0

    init(mostTaps: MicButtonTaps) {
        self.mostTaps = mostTaps
    }

    /// Returns the earlier group if this press came after it was complete.
    mutating func press(at now: TimeInterval) -> MicButtonTaps? {
        guard downAt == nil else { return nil }
        if now < quietUntil {
            // One tap too many is a slip, not a new single tap.
            quietUntil = now + Self.tapWindow
            return nil
        }
        if count > 0, let lastReleaseAt, now - lastReleaseAt < Self.bounce {
            count -= 1
            downAt = lastDownAt
            deadline = nil
            return nil
        }
        let earlier = expire(at: now)
        downAt = now
        lastDownAt = now
        deadline = nil
        return earlier
    }

    mutating func release(at now: TimeInterval) -> MicButtonTaps? {
        guard let start = downAt else { return nil }
        downAt = nil
        lastReleaseAt = now
        guard now - start <= Self.maximumHold else {
            // A long hold cancels the taps before it too.
            finish(quietUntil: now + Self.tapWindow)
            return nil
        }
        count += 1
        if count == mostTaps.rawValue {
            finish(quietUntil: now + Self.tapWindow)
            return mostTaps
        }
        deadline = max(start + Self.tapWindow, now + Self.minimumGapAfterRelease)
        return nil
    }

    /// The finished group once `deadline` has passed.
    mutating func expire(at now: TimeInterval) -> MicButtonTaps? {
        guard let deadline, now >= deadline else { return nil }
        let taps = MicButtonTaps(rawValue: count)
        finish(quietUntil: 0)
        return now - deadline <= Self.staleAfter ? taps : nil
    }

    private mutating func finish(quietUntil: TimeInterval) {
        count = 0
        deadline = nil
        self.quietUntil = quietUntil
    }
}
