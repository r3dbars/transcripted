// ObservabilityLogRotation.swift
// Rename-based rotation for append-only JSONL observability logs.

import Foundation

/// Shared crash-safe prepare sequence for append-only JSONL observability logs:
/// ensure the private directory, rotate a past-threshold file, create the log
/// owner-only, re-tighten a pre-existing file, and open a write handle. Used by
/// `EventReporter`'s event log and `ReliabilityPacketRecorder` so the two
/// writers cannot drift; callers keep their own diagnostics via the callbacks.
enum ObservabilityLogFilePreparation {
    static func openPreparedHandle(
        at fileURL: URL,
        onDirectoryError: (String) -> Void,
        onRotated: () -> Void = {},
        onCreated: () -> Void = {},
        onOpenError: (String) -> Void
    ) -> FileHandle? {
        let storageDir = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createPrivateDirectory(at: storageDir)
        } catch {
            onDirectoryError(ObservabilityTextRedactor.redact(error.localizedDescription))
            return nil
        }

        // Rotate by renaming to `<name>.<ext>.1`: O(1) and atomic, and a writer holding
        // the old descriptor keeps appending to the rotated file. One generation is kept.
        if let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.size] as? UInt64,
           size > TranscriptedConstants.jsonlLogRotationThreshold {
            let rotatedURL = fileURL.appendingPathExtension("1")
            try? FileManager.default.removeItem(at: rotatedURL)
            do {
                try FileManager.default.moveItem(at: fileURL, to: rotatedURL)
                FileManager.default.restrictFileToOwnerOnly(at: rotatedURL)
                onRotated()
            } catch {
                fputs("⚠️ LOG | failed to rotate \(fileURL.lastPathComponent): \(ObservabilityTextRedactor.redact(error.localizedDescription))\n", stderr)
            }
        }

        if !FileManager.default.fileExists(atPath: fileURL.path) {
            FileManager.default.createFile(
                atPath: fileURL.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            )
            onCreated()
        }
        FileManager.default.restrictFileToOwnerOnly(at: fileURL)

        do {
            return try FileHandle(forWritingTo: fileURL)
        } catch {
            onOpenError(ObservabilityTextRedactor.redact(error.localizedDescription))
            return nil
        }
    }
}
