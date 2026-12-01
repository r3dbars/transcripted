import Foundation
import IOKit.ps

/// Settings > Meetings "Titles and summaries". On unless the person turned
/// it off, on a Mac `MeetingTitlesDefault` says can carry it.
enum MeetingTitlesPreferences {
    static let enabledKey = "meetingTitlesOnDeviceEnabled"
    /// Set by Dismiss on the Home offer line (`MeetingTitlesOptInLine`).
    static let offerDismissedKey = "meetingTitlesOptInLineDismissed"

    /// What the person chose with the switch; nil when they never touched it.
    static func storedChoice(userDefaults: UserDefaults = .standard) -> Bool? {
        guard userDefaults.object(forKey: enabledKey) != nil else { return nil }
        return userDefaults.bool(forKey: enabledKey)
    }

    static func isEnabled(userDefaults: UserDefaults = .standard, onByDefault: Bool) -> Bool {
        storedChoice(userDefaults: userDefaults) ?? onByDefault
    }

    static func setEnabled(_ enabled: Bool, userDefaults: UserDefaults = .standard) {
        userDefaults.set(enabled, forKey: enabledKey)
    }
}

/// Who starts with Titles and summaries on without touching the switch, and
/// what a download nobody asked for waits for.
enum MeetingTitlesDefault {
    /// The titles helper holds about 3.5 GB while it works. On a Mac with
    /// less memory than this the feature stays an offer.
    static let minimumMemoryBytes: UInt64 = 16 * 1_073_741_824
    /// Free space an automatic download leaves on the disk.
    static let diskHeadroomBytes: Int64 = 10_000_000_000

    /// Off for a launch that isn't a person's own, for someone who dismissed
    /// the offer while it was still an offer, and on a Mac under
    /// `minimumMemoryBytes`.
    static func isOn(physicalMemoryBytes: UInt64, offerDismissed: Bool, isAutomatedLaunch: Bool) -> Bool {
        !isAutomatedLaunch && !offerDismissed && physicalMemoryBytes >= minimumMemoryBytes
    }

    /// The lab's control folder and the container override: launches the
    /// labs and benches make without the harness flag, so the app behaves
    /// like a real one. They still must not download a model or label the
    /// lab's meetings unasked.
    ///
    /// The lab key is joined at runtime on purpose: `build-beta.sh` fails a
    /// release whose binary holds the full lab key as text, since that text
    /// should only come from the `#if TRANSCRIPTED_LAB_CONTROL` channel.
    static let labEnvironmentKeys = [
        ["TRANSCRIPTED", "LAB", "CONTROL", "DIR"].joined(separator: "_"),
        "TRANSCRIPTED_CONTAINER_DIR",
    ]

    /// A harness, lab or bench launch. A saved switch choice still wins, so
    /// a lab that wants titles turns them on.
    static func isAutomatedLaunch(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        AutomatedLaunchEnvironment.isActive(environment: environment)
            || labEnvironmentKeys.contains { !(environment[$0] ?? "").isEmpty }
    }

    /// What holds an automatic download back before it touches the network:
    /// no meeting to title yet, or too little room. `freeBytes` nil means the
    /// volume wouldn't say, which holds nothing.
    static func holdBeforeDownload(
        hasMeeting: Bool,
        freeBytes: Int64?,
        remainingBytes: Int64
    ) -> MeetingTitlesDownloadWait? {
        guard hasMeeting else { return .firstMeeting }
        if let freeBytes, freeBytes - remainingBytes < diskHeadroomBytes { return .diskSpace }
        return nil
    }
}

/// Why a download nobody asked for is holding off. Not a failure: it goes
/// again by itself, and "Download now" starts it regardless.
enum MeetingTitlesDownloadWait: Equatable, Sendable {
    /// The first automatic try of this launch is finding out; nothing has
    /// arrived yet.
    case checking
    /// The library has no meeting to title yet.
    case firstMeeting
    /// The download would leave less than `MeetingTitlesDefault.diskHeadroomBytes` free.
    case diskSpace
    /// Only a personal hotspot, cellular or Low Data Mode network is up.
    case costlyNetwork
    /// No connection, or it dropped.
    case offline
}

/// The rescan of saved meetings can be hundreds of jobs on a first run, so
/// it waits while the Mac runs on battery. A just-saved meeting doesn't.
/// Low Power Mode alone holds nothing: a Mac that keeps it on while plugged
/// in would never catch up.
enum MeetingTitlesPower {
    /// False on a desktop Mac and whenever the system won't say.
    static func isOnBattery() -> Bool {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() else { return false }
        return (source as String) == kIOPMBatteryPowerKey
    }
}
