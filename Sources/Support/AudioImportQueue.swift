// AudioImportQueue.swift
// Files the user asked to transcribe that haven't been handed to the meeting
// import flow yet.
//
// MeetingSessionController.importAudioFile(from:) takes one file and refuses
// while a meeting is capturing (starting/recording/stopping) so it can't
// disturb the live recording's state. The app keeps this FIFO in front of it:
// the open panel and drag and drop both add here, the app feeds files one at a
// time while nothing is capturing, and anything added during a recording
// waits until that recording stops. Once handed over, the meeting
// transcription queue owns the file like any other import.

import Foundation
import UniformTypeIdentifiers

struct AudioImportQueue {
    private(set) var pending: [URL] = []
    /// The file popped for hand-off that the import flow hasn't taken yet
    /// (it may still be copying). Dropping it again meanwhile is a repeat.
    private(set) var handingOff: URL?

    var isEmpty: Bool { pending.isEmpty }
    var count: Int { pending.count }

    /// Adds files in order, skipping any already waiting or still being
    /// handed off. Returns how many were actually added.
    @discardableResult
    mutating func add(_ urls: [URL]) -> Int {
        var added = 0
        let handingOffKey = handingOff.map(Self.identity(of:))
        for url in urls {
            let key = Self.identity(of: url)
            guard key != handingOffKey,
                  !pending.contains(where: { Self.identity(of: $0) == key }) else { continue }
            pending.append(url)
            added += 1
        }
        return added
    }

    /// Takes the next file for hand-off. It counts as handed off (and a
    /// repeat drop of it is skipped) until `finishHandOff(_:)` or `pushFront(_:)`.
    mutating func popFirst() -> URL? {
        guard !pending.isEmpty else { return nil }
        let url = pending.removeFirst()
        handingOff = url
        return url
    }

    /// The import flow answered for `url` (took it or refused it).
    mutating func finishHandOff(_ url: URL) {
        guard let handingOff, Self.identity(of: handingOff) == Self.identity(of: url) else { return }
        self.handingOff = nil
    }

    /// Puts a file back at the head of the line, used when a hand-off was
    /// refused because a recording started in the meantime.
    mutating func pushFront(_ url: URL) {
        finishHandOff(url)
        let key = Self.identity(of: url)
        pending.removeAll { Self.identity(of: $0) == key }
        pending.insert(url, at: 0)
    }

    /// The files in `urls` the import flow can take: regular files whose type
    /// is audio or audio+video (the same types the open panel allows). Folders
    /// and everything else are dropped. Order is kept.
    static func importableFiles(from urls: [URL]) -> [URL] {
        urls.filter { url in
            guard url.isFileURL, !url.hasDirectoryPath else { return false }
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
               isDirectory.boolValue {
                return false
            }
            return isImportableType(url)
        }
    }

    static func isImportableType(_ url: URL) -> Bool {
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)
            ?? UTType(filenameExtension: url.pathExtension)
        guard let type else { return false }
        return type.conforms(to: .audio) || type.conforms(to: .audiovisualContent)
    }

    private static func identity(of url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }
}
