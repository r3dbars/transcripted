// CustomDictionaryTransaction.swift
//
// Shared source: the app build compiles this same file into its own module
// (scripts/entrypoints/lib/swiftc-app-args.sh), and the MCP helper and the
// CLI get it through TranscriptedCaptureKit. There is one copy.
//
// Every write to the dictionary preference, from any process, is one
// transaction: take the lock file, make this process re-read the domain from
// cfprefsd (so a value another process saved is seen even when this process
// has the old one cached), read, change, write, push the write to cfprefsd,
// read it back, release. The Settings editor, the app's approval prompt and
// the CLI all go through here, so none of them saves a stale copy over
// another's words. The MCP helper never writes the dictionary.
//
// The lock is `custom-dictionary.lock` in the app's Application Support
// folder (`CustomDictionaryLockFile.name`), the one path every writer agrees
// on. It fails closed: a lock that can't be opened, or isn't free within
// `lockTimeout`, is an error, never an unlocked write and never an endless
// wait (Settings saves on the main actor with a short timeout, so a stuck CLI
// can't freeze it). Pure Foundation.

import Foundation

enum CustomDictionaryLockFile {
    static let name = "custom-dictionary.lock"
}

struct CustomDictionaryTransactionError: Error, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
}

enum CustomDictionaryTransaction {
    /// Runs `change` on the freshly read text under the lock at `lockURL`.
    /// `change` returns the text to save, or nil to save nothing. Returns the
    /// text that is saved afterwards. Throws when the lock can't be taken or
    /// the saved text doesn't read back.
    @discardableResult
    static func run(
        defaults: UserDefaults,
        domain: String,
        lockURL: URL,
        lockTimeout: TimeInterval = 10,
        _ change: (String) throws -> String?
    ) throws -> String {
        try withLock(at: lockURL, timeout: lockTimeout) {
            CFPreferencesAppSynchronize(domain as CFString)
            let current = defaults.string(forKey: CustomDictionaryFormat.preferenceKey) ?? ""
            guard let updated = try change(current) else { return current }
            defaults.set(updated, forKey: CustomDictionaryFormat.preferenceKey)
            CFPreferencesAppSynchronize(domain as CFString)
            let saved = defaults.string(forKey: CustomDictionaryFormat.preferenceKey) ?? ""
            guard saved == updated else {
                throw CustomDictionaryTransactionError("The dictionary didn't save. Try again in a moment.")
            }
            return saved
        }
    }

    /// Holds an exclusive `flock` on `url` for `body`, waiting at most
    /// `timeout` for it. Creates the file (and its folder, owner-only) when
    /// missing; never follows a symlink.
    static func withLock<T>(at url: URL, timeout: TimeInterval = 10, _ body: () throws -> T) throws -> T {
        let folder = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: folder.path) {
            do {
                try FileManager.default.createDirectory(
                    at: folder,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                throw CustomDictionaryTransactionError("The dictionary lock folder couldn't be created.")
            }
        }
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw CustomDictionaryTransactionError("The dictionary lock couldn't be opened.")
        }
        defer { close(fd) }
        let deadline = Date().addingTimeInterval(timeout)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let error = errno
            guard error == EWOULDBLOCK || error == EINTR else {
                throw CustomDictionaryTransactionError("The dictionary lock couldn't be taken.")
            }
            guard Date() < deadline else {
                throw CustomDictionaryTransactionError("The dictionary is busy (another save is running). Try again in a moment.")
            }
            usleep(2_000)
        }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
}
