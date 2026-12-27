import CoreGraphics
import Foundation

/// Tells a Mac someone is using from one that only woke up for a moment.
///
/// A closed MacBook keeps waking itself for background work (a "dark wake").
/// macOS posts no wake notice for it and the audio hardware stays off, but the
/// app runs and awake time adds up. Rebuilding capture then can only fail.
enum MacSleepState {
    struct Display: Equatable {
        let isBuiltIn: Bool
        let isAsleep: Bool
    }

    /// True when no screen is in use: all of them are off, or the lid is shut
    /// and nothing else is lit. A Mac with no display at all and no closed lid
    /// (a headless mini) reads as awake.
    static func looksAsleep(displays: [Display], lidClosed: Bool) -> Bool {
        let hasScreenInUse = displays.contains { display in
            !display.isAsleep && !(lidClosed && display.isBuiltIn)
        }
        return !hasScreenInUse && (lidClosed || !displays.isEmpty)
    }

    static func looksAsleep() -> Bool {
        looksAsleep(displays: onlineDisplays(), lidClosed: MacLidState.isClosed())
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
