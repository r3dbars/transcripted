// SecureEventInputSource.swift
// Live Carbon / IOKit / AppKit adapters behind the protocols the warning
// policy and monitor use. Fast tests inject fakes and never call this file's
// live types; the parser for IOConsoleUsers lives on the policy.

import AppKit
import Carbon
import Darwin
import Foundation
import IOKit

struct SecureEventInputProcessStartTime: Equatable, Hashable, Sendable {
    let seconds: Int64
    let microseconds: Int32
}

struct SecureEventInputProcessIdentity: Equatable, Hashable, Sendable {
    let processID: Int32
    let startTime: SecureEventInputProcessStartTime?
}

protocol SecureEventInputReading: AnyObject {
    func isEnabled() -> Bool
    func ownerProcessID() -> Int32?
}

protocol SecureEventInputProcessNaming {
    func runningApplicationDisplayName(forProcessID pid: Int32) -> String?
    func processName(forProcessID pid: Int32) -> String?
    func processStartTime(forProcessID pid: Int32) -> SecureEventInputProcessStartTime?
}

extension SecureEventInputProcessNaming {
    func processStartTime(forProcessID pid: Int32) -> SecureEventInputProcessStartTime? { nil }
}

final class LiveSecureEventInputSource: SecureEventInputReading {
    /// Carbon's public on/off. While this is true, session-level event taps
    /// do not receive standard keystrokes (Apple TN2150).
    func isEnabled() -> Bool {
        IsSecureEventInputEnabled()
    }

    func ownerProcessID() -> Int32? {
        SecureEventInputIORegistry.ownerProcessID()
    }
}

struct LiveSecureEventInputProcessNamer: SecureEventInputProcessNaming {
    func runningApplicationDisplayName(forProcessID pid: Int32) -> String? {
        NSRunningApplication(processIdentifier: pid_t(pid))?.localizedName
    }

    func processName(forProcessID pid: Int32) -> String? {
        Self.readProcessName(forProcessID: pid)
    }

    func processStartTime(forProcessID pid: Int32) -> SecureEventInputProcessStartTime? {
        Self.readProcessStartTime(forProcessID: pid)
    }

    /// Resolves the owner's display name off the main thread so a slow
    /// LaunchServices reply (`NSRunningApplication.localizedName`) never
    /// blocks the main actor (Sentry APPLE-MACOS-7F).
    static func resolveDisplayNameOffMain(forProcessID pid: Int32) async -> String? {
        let runningApplicationName = await RunningApplicationsReader.localizedName(
            forProcessID: pid_t(pid)
        )
        let processName = readProcessName(forProcessID: pid)
        return SecureKeyboardEntryWarningPolicy.resolveOwnerDisplayName(
            processID: pid,
            runningApplicationName: runningApplicationName,
            processName: processName
        )
    }

    static func readProcessName(forProcessID pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        let length = proc_name(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    /// Reads the process start timestamp from BSD `sysctl` (`KERN_PROC_PID`).
    /// Fast kernel read with no LaunchServices XPC, used to detect PID reuse
    /// without re-querying `NSRunningApplication.localizedName`.
    static func readProcessStartTime(forProcessID pid: Int32) -> SecureEventInputProcessStartTime? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        let status = sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0)
        guard status == 0,
              size >= MemoryLayout<kinfo_proc>.stride,
              info.kp_proc.p_pid == pid else {
            return nil
        }
        let start = info.kp_proc.p_starttime
        return SecureEventInputProcessStartTime(
            seconds: Int64(start.tv_sec),
            microseconds: Int32(start.tv_usec)
        )
    }
}

enum SecureEventInputIORegistry {
    /// Public IOKit only. `IOConsoleUsers` / `kCGSSessionSecureInputPID` live
    /// on the IORegistry root, not the IOResources node — looking up
    /// IOResources first always misses.
    static func ownerProcessID() -> Int32? {
        guard let users = consoleUsersFromRoot() else { return nil }
        return SecureKeyboardEntryWarningPolicy.ownerProcessID(fromConsoleUsers: users)
    }

    private static func consoleUsersFromRoot() -> [[String: Any]]? {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }
        return consoleUsers(from: root)
    }

    private static func consoleUsers(from entry: io_registry_entry_t) -> [[String: Any]]? {
        guard let property = IORegistryEntryCreateCFProperty(
            entry,
            SecureEventInputRegistryKeys.consoleUsers as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return nil
        }
        return dictionaries(from: property)
    }

    static func dictionaries(from property: CFTypeRef) -> [[String: Any]]? {
        if let users = property as? [[String: Any]] {
            return users
        }
        guard let array = property as? [Any] else { return nil }
        return array.compactMap { $0 as? [String: Any] }
    }
}
