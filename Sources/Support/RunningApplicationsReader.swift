// RunningApplicationsReader.swift
// Reads the running apps' bundle IDs off the main thread.
//
// `NSRunningApplication.bundleIdentifier` can make a synchronous
// LaunchServices call the first time it is read for an app. On one 1.1.66
// Mac that call blocked the main thread for 5+ seconds, several times in
// half an hour, inside an async job on the main actor (meeting detection's
// scan or its app-launch handler; the app frame was unsymbolicated). These
// reads now run on one serial queue, so a slow LaunchServices reply only
// delays that work and never freezes the app. Reading here also warms each
// app's cached info, so a later main-thread read is usually instant. A serial queue (not a detached task)
// keeps a stuck reply from tying up Swift's shared thread pool.

import AppKit

struct RunningApplicationInfo: Sendable {
    let processIdentifier: pid_t
    let bundleIdentifier: String?
    let isRegularApp: Bool
}

struct RunningApplicationDisplayInfo: Sendable {
    let bundleIdentifier: String
    let localizedName: String?
}

struct RunningApplicationIdentity: Sendable {
    let localizedName: String?
    let bundleIdentifier: String?
}

enum RunningApplicationsReader {
    private static let readQueue = DispatchQueue(
        label: "com.transcripted.running-applications",
        qos: .userInitiated
    )

    static func applications() async -> [RunningApplicationInfo] {
        await withCheckedContinuation { continuation in
            readQueue.async {
                let apps = NSWorkspace.shared.runningApplications.map { app in
                    RunningApplicationInfo(
                        processIdentifier: app.processIdentifier,
                        bundleIdentifier: app.bundleIdentifier,
                        isRegularApp: app.activationPolicy == .regular
                    )
                }
                continuation.resume(returning: apps)
            }
        }
    }

    static func bundleIdentifiers() async -> Set<String> {
        Set(await applications().compactMap(\.bundleIdentifier))
    }

    /// One app's bundle ID. A just-launched app's `NSRunningApplication`
    /// has no cached info yet, so its first read is the slow one.
    static func bundleIdentifier(of app: NSRunningApplication) async -> String? {
        await withCheckedContinuation { continuation in
            readQueue.async {
                continuation.resume(returning: app.bundleIdentifier)
            }
        }
    }

    /// One running process's LaunchServices display name, read off the main
    /// thread. `NSRunningApplication.localizedName` can trigger synchronous
    /// LaunchServices XPC (`_LSCopyApplicationInformation`), which hung the
    /// main thread for 5+ seconds when polled during Secure Keyboard Entry
    /// (Sentry APPLE-MACOS-7F).
    static func localizedName(forProcessID pid: pid_t) async -> String? {
        guard pid > 0 else { return nil }
        return await withCheckedContinuation { continuation in
            readQueue.async {
                continuation.resume(returning: NSRunningApplication(processIdentifier: pid)?.localizedName)
            }
        }
    }

    /// One running process's LaunchServices display name and bundle ID, read
    /// off the main thread.
    static func identity(forProcessID pid: pid_t) async -> RunningApplicationIdentity {
        guard pid > 0 else { return RunningApplicationIdentity(localizedName: nil, bundleIdentifier: nil) }
        return await withCheckedContinuation { continuation in
            readQueue.async {
                let app = NSRunningApplication(processIdentifier: pid)
                continuation.resume(returning: RunningApplicationIdentity(
                    localizedName: app?.localizedName,
                    bundleIdentifier: app?.bundleIdentifier
                ))
            }
        }
    }

    /// Foreground-capable running apps and their display names for Settings
    /// pickers, read off the main thread.
    static func regularApplicationsWithNames(
        excludingBundleID excludedBundleID: String?
    ) async -> [RunningApplicationDisplayInfo] {
        await withCheckedContinuation { continuation in
            readQueue.async {
                let apps = NSWorkspace.shared.runningApplications.compactMap { app -> RunningApplicationDisplayInfo? in
                    guard app.activationPolicy == .regular,
                          let bundleID = app.bundleIdentifier,
                          bundleID != excludedBundleID else {
                        return nil
                    }
                    return RunningApplicationDisplayInfo(
                        bundleIdentifier: bundleID,
                        localizedName: app.localizedName
                    )
                }
                continuation.resume(returning: apps)
            }
        }
    }

    /// Installed app display names for bundle identifiers not currently
    /// running. `NSWorkspace.urlForApplication(withBundleIdentifier:)` queries
    /// LaunchServices synchronously, so keep it off the main thread.
    static func installedApplicationNames(
        forBundleIdentifiers bundleIDs: [String]
    ) async -> [String: String] {
        guard !bundleIDs.isEmpty else { return [:] }
        return await withCheckedContinuation { continuation in
            readQueue.async {
                var names: [String: String] = [:]
                for id in bundleIDs {
                    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                        names[id] = url.deletingPathExtension().lastPathComponent
                    }
                }
                continuation.resume(returning: names)
            }
        }
    }
}
