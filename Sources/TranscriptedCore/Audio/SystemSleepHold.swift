import CoreGraphics
import Foundation

/// Tells a Mac someone is using from one that only woke up for a moment.
///
/// A closed MacBook keeps waking itself for background work (a "dark wake").
/// macOS posts no wake notice for it and the audio hardware stays off, but the
/// app runs and awake time adds up. Rebuilding capture then can only fail.
public enum MacSleepState {
    struct Display: Equatable {
        let isBuiltIn: Bool
        let isAsleep: Bool
    }

    /// True when the lid is shut and no other screen is lit. With the lid
    /// open, screens that went to sleep don't count: the Mac can be awake
    /// with its displays off, and a missed wake notice must not hold capture
    /// forever. A dark wake with the lid open reads as awake here; a wake
    /// rebuild that then fails while no screen is lit waits again instead of
    /// spending its retries (`screensAreOff`).
    static func looksAsleep(displays: [Display], lidClosed: Bool) -> Bool {
        lidClosed && screensAreOff(displays: displays, lidClosed: lidClosed)
    }

    /// True when no screen is in use: all of them are off, or the lid is shut
    /// and nothing else is lit. A Mac with no display at all and no closed lid
    /// (a headless mini) reads as awake.
    static func screensAreOff(displays: [Display], lidClosed: Bool) -> Bool {
        let hasScreenInUse = displays.contains { display in
            !display.isAsleep && !(lidClosed && display.isBuiltIn)
        }
        return !hasScreenInUse && (lidClosed || !displays.isEmpty)
    }

    public static func looksAsleep() -> Bool {
        looksAsleep(displays: onlineDisplays(), lidClosed: MacLidState.isClosed())
    }

    static func screensAreOff() -> Bool {
        screensAreOff(displays: onlineDisplays(), lidClosed: MacLidState.isClosed())
    }

    private static func onlineDisplays() -> [Display] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map {
            Display(isBuiltIn: CGDisplayIsBuiltin($0) != 0, isAsleep: CGDisplayIsAsleep($0) != 0)
        }
    }
}

/// How long a will-sleep notice may hold capture recovery off.
///
/// The hold runs on awake time and expires, so a wake notice that never comes
/// can't leave a meeting unrecorded. Awake time also adds up in dark wakes, so
/// on its own the limit ran out with the lid still shut: recovery used up its
/// attempts on hardware that was off and ended the meeting (APPLE-MACOS-2D).
enum SystemSleepHoldPolicy {
    enum Decision: Equatable {
        /// Inside the limit.
        case hold
        /// Past the limit, but the Mac is still asleep. Start the limit over.
        case holdAgain
        /// Past the limit on a Mac in use. The wake notice was missed.
        case release
    }

    static func decision(
        heldFor awakeTime: TimeInterval,
        limit: TimeInterval,
        macLooksAsleep: () -> Bool
    ) -> Decision {
        guard awakeTime > limit else { return .hold }
        return macLooksAsleep() ? .holdAgain : .release
    }
}
