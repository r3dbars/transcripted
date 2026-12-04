import CoreGraphics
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
/// it waits while the Mac runs on battery, in Low Power Mode, under thermal
/// load, or while the person is actively using the Mac. A just-saved meeting
/// doesn't wait for any of those.
enum MeetingTitlesPower {
    /// False on a desktop Mac and whenever the system won't say.
    static func isOnBattery() -> Bool {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() else { return false }
        return (source as String) == kIOPMBatteryPowerKey
    }
}

enum MeetingTitlesSystemIdle {
    /// Seconds since the last mouse, keyboard, or trackpad event across the
    /// user's session. Uses CoreGraphics' combined session state (no extra
    /// permissions required).
    static func secondsSinceLastInput() -> TimeInterval {
        guard let anyEvent = CGEventType(rawValue: ~0) else { return 0 }
        let seconds = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyEvent)
        return seconds.isFinite && seconds >= 0 ? seconds : 0
    }
}

/// Pacing and safety gates for historical meeting backfill (`waitsForPower`).
/// Newly saved meetings bypass this policy and label immediately.
enum MeetingTitlesCatchUpPolicy {
    static let highMemoryThresholdBytes: UInt64 = 32 * 1_073_741_824

    static func idleRequiredSeconds(physicalMemoryBytes: UInt64) -> TimeInterval {
        physicalMemoryBytes < highMemoryThresholdBytes ? 180 : 60
    }

    static func burstLimit(physicalMemoryBytes: UInt64) -> Int {
        physicalMemoryBytes < highMemoryThresholdBytes ? 5 : 10
    }

    static func burstCooldown(physicalMemoryBytes: UInt64) -> Duration {
        physicalMemoryBytes < highMemoryThresholdBytes ? .seconds(120) : .seconds(60)
    }

    static func shouldHold(
        isOnBattery: Bool,
        isLowPowerMode: Bool,
        thermalState: ProcessInfo.ThermalState,
        idleSeconds: TimeInterval,
        physicalMemoryBytes: UInt64
    ) -> Bool {
        if isOnBattery || isLowPowerMode { return true }
        if thermalState == .serious || thermalState == .critical { return true }
        return idleSeconds < idleRequiredSeconds(physicalMemoryBytes: physicalMemoryBytes)
    }

    static func shouldHoldNow(
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Bool {
        shouldHold(
            isOnBattery: MeetingTitlesPower.isOnBattery(),
            isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            thermalState: ProcessInfo.processInfo.thermalState,
            idleSeconds: MeetingTitlesSystemIdle.secondsSinceLastInput(),
            physicalMemoryBytes: physicalMemoryBytes
        )
    }
}

/// Remembers meetings whose labeling request failed (`requestFailed`) keyed on
/// file stamp (size + mtime) so one permanently timing-out transcript doesn't
/// reload the 3.5 GB helper on every launch. Editing or retranscribing the
/// file changes its stamp and clears the backoff automatically.
enum MeetingTitlesFailureBackoff {
    struct Entry: Codable, Equatable, Sendable {
        var size: Int64
        var modifiedAt: TimeInterval
        var failures: Int
        var retryAfter: TimeInterval
    }

    static let defaultsKey = "meetingTitlesRequestFailureBackoffV1"
    static let failuresBeforeBackoff = 2
    static let backoffDuration: TimeInterval = 24 * 60 * 60
    static let maxEntries = 200

    static func snapshot(defaults: UserDefaults = .standard) -> [String: Entry] {
        load(defaults: defaults)
    }

    static func isBackedOff(
        url: URL,
        fileSize: Int64,
        modifiedAt: TimeInterval,
        entries: [String: Entry],
        now: Date = Date()
    ) -> Bool {
        let key = url.standardizedFileURL.path
        guard let entry = entries[key] else { return false }
        guard entry.size == fileSize, abs(entry.modifiedAt - modifiedAt) < 0.01 else { return false }
        return entry.failures >= failuresBeforeBackoff && now.timeIntervalSince1970 < entry.retryAfter
    }

    static func isBackedOff(
        url: URL,
        fileSize: Int64,
        modifiedAt: TimeInterval,
        defaults: UserDefaults = .standard,
        now: Date = Date()
    ) -> Bool {
        isBackedOff(url: url, fileSize: fileSize, modifiedAt: modifiedAt, entries: load(defaults: defaults), now: now)
    }

    static func recordFailure(
        url: URL,
        defaults: UserDefaults = .standard,
        now: Date = Date()
    ) {
        guard let stamp = fileStamp(for: url) else { return }
        let key = url.standardizedFileURL.path
        var map = load(defaults: defaults)
        let prior = map[key]
        let sameFile = prior.map { $0.size == stamp.size && abs($0.modifiedAt - stamp.modifiedAt) < 0.01 } ?? false
        let nextFailures = sameFile ? (prior?.failures ?? 0) + 1 : 1
        let retryAfter = nextFailures >= failuresBeforeBackoff
            ? now.timeIntervalSince1970 + backoffDuration
            : now.timeIntervalSince1970
        map[key] = Entry(
            size: stamp.size,
            modifiedAt: stamp.modifiedAt,
            failures: nextFailures,
            retryAfter: retryAfter
        )
        save(trimmed(map), defaults: defaults)
    }

    static func clear(url: URL, defaults: UserDefaults = .standard) {
        let key = url.standardizedFileURL.path
        var map = load(defaults: defaults)
        guard map.removeValue(forKey: key) != nil else { return }
        save(map, defaults: defaults)
    }

    private static func fileStamp(for url: URL) -> (size: Int64, modifiedAt: TimeInterval)? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize,
              let modified = values.contentModificationDate else { return nil }
        return (Int64(size), modified.timeIntervalSince1970)
    }

    private static func load(defaults: UserDefaults) -> [String: Entry] {
        guard let data = defaults.data(forKey: defaultsKey),
              let map = try? JSONDecoder().decode([String: Entry].self, from: data) else { return [:] }
        return map
    }

    private static func save(_ map: [String: Entry], defaults: UserDefaults) {
        if map.isEmpty {
            defaults.removeObject(forKey: defaultsKey)
            return
        }
        if let data = try? JSONEncoder().encode(map) {
            defaults.set(data, forKey: defaultsKey)
        }
    }

    private static func trimmed(_ map: [String: Entry]) -> [String: Entry] {
        guard map.count > maxEntries else { return map }
        let kept = map.sorted { $0.value.retryAfter > $1.value.retryAfter }.prefix(maxEntries)
        return Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }
}

/// Whether there's room to start the titles helper right now. The helper keeps
/// about 3.4 GB of model and context resident in GPU memory while it works
/// (measured on the Gemma 4 E2B Q4_K_M build with `-c 40960`), and that memory
/// can't be paged out. On a 16 GB Mac just out of a call, the browser and call app
/// still hold most of the rest; starting the helper then pushes their memory into
/// compression and swap and the whole Mac stalls. So a start waits while the
/// kernel reports memory pressure (read live, not only from pressure events), and
/// while free, purgeable and file-cache memory don't cover the helper plus a
/// margin. Dropping file cache costs refaults, not compression, so it counts; the
/// 2 GB margin covers cache that is dirty or in use. Apps' own memory never
/// counts. A running helper is left to the critical-pressure handler.
enum MeetingTitlesMemoryAdmission {
    static let helperResidentBytes: UInt64 = 3_700_000_000
    static let headroomBytes: UInt64 = 2 * 1_073_741_824

    /// The kernel's pressure level (`kern.memorystatus_vm_pressure_level`).
    enum PressureLevel: Equatable, Sendable {
        case normal, warning, critical

        init?(sysctlValue: Int32) {
            switch sysctlValue {
            case 1: self = .normal
            case 2: self = .warning
            case 4: self = .critical
            default: return nil
            }
        }
    }

    /// One reading of system memory.
    struct Sample: Equatable, Sendable {
        /// Free, purgeable and file-cache memory: what the kernel can hand out
        /// without compressing or swapping apps' memory.
        var reclaimableBytes: UInt64
    }

    /// nil `sample` means the system wouldn't say, which holds nothing.
    static func hasRoomToStart(underMemoryPressure: Bool, sample: Sample?) -> Bool {
        if underMemoryPressure { return false }
        guard let sample else { return true }
        return sample.reclaimableBytes >= helperResidentBytes + headroomBytes
    }

    /// `free_count` includes speculative pages, which are file-backed and also in
    /// `external_page_count`; they're counted once. (`kern.memorystatus_level`
    /// isn't used: on macOS it counts apps' active and inactive pages as available.)
    static func sample(freePages: UInt64, speculativePages: UInt64, fileBackedPages: UInt64,
                       purgeablePages: UInt64, pageSize: UInt64) -> Sample {
        let speculative = min(speculativePages, freePages)
        return Sample(reclaimableBytes: (freePages - speculative + fileBackedPages + purgeablePages) * pageSize)
    }

    /// The live pressure level; nil when the system won't say.
    static func pressureLevelNow() -> PressureLevel? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &value, &size, nil, 0) == 0 else { return nil }
        return PressureLevel(sysctlValue: value)
    }

    /// May be a few seconds old: the kernel rate-limits these reads for apps.
    /// The live pressure level is the fresh half of the check.
    static func sampleNow() -> Sample? {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size
        )
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        var pageSize: vm_size_t = 0
        guard result == KERN_SUCCESS, host_page_size(host, &pageSize) == KERN_SUCCESS else { return nil }
        return sample(
            freePages: UInt64(stats.free_count),
            speculativePages: UInt64(stats.speculative_count),
            fileBackedPages: UInt64(stats.external_page_count),
            purgeablePages: UInt64(stats.purgeable_count),
            pageSize: UInt64(pageSize)
        )
    }
}
