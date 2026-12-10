// CaptureLibraryChangeBroadcaster.swift
// Coalesces "a saved meeting's files changed on disk" (recompression, renames,
// backfills) into one debounced notification so Home re-resolves its cache.

import Foundation

extension Notification.Name {
    /// Posted (debounced) after background post-save processing changes a saved
    /// meeting's on-disk audio or transcript files. `userInfo` carries the
    /// affected transcript identifiers under
    /// `CaptureLibraryChange.affectedTranscriptIDsKey` (an empty array means a
    /// library-wide change of unknown scope).
    static let meetingCaptureArtifactsDidChange = Notification.Name(
        "Transcripted.MeetingCaptureArtifactsDidChange"
    )
}

enum CaptureLibraryChange {
    /// `userInfo` key holding `[String]` transcript identifiers
    /// (`URL.standardizedFileURL.path`). An empty array means the change scope is
    /// library-wide / unknown.
    static let affectedTranscriptIDsKey = "affectedTranscriptIDs"

    /// Stable identifier for a transcript URL, matching `RecentMeetingItem.id`
    /// (the transcript path) so subscribers can correlate by id when they want to.
    static func id(for transcriptURL: URL) -> String {
        transcriptURL.standardizedFileURL.path
    }
}

/// Coalesces a burst of "capture files changed" producer calls into a single
/// debounced notification. `@MainActor` so the pending state needs no locking;
/// producers running off the main actor hop on with `MainActor.run`.
@MainActor
final class CaptureLibraryChangeBroadcaster {
    static let shared = CaptureLibraryChangeBroadcaster()

    private var pendingIDs: Set<String> = []
    private var hasLibraryWidePending = false
    private var isFlushScheduled = false

    private init() {}

    /// Record that the on-disk artifacts for the given saved transcripts changed.
    /// An empty array signals a library-wide change of unknown scope. Repeated
    /// calls within the debounce window coalesce into a single notification that
    /// carries the union of affected identifiers.
    func noteArtifactsChanged(transcriptURLs: [URL]) {
        if transcriptURLs.isEmpty {
            hasLibraryWidePending = true
        } else {
            for url in transcriptURLs {
                pendingIDs.insert(CaptureLibraryChange.id(for: url))
            }
        }
        scheduleFlushIfNeeded()
    }

    /// Convenience for the library-wide / unknown-scope case (e.g. launch and
    /// settings backfill passes that touch many meetings).
    func noteLibraryWideChange() {
        noteArtifactsChanged(transcriptURLs: [])
    }

    private func scheduleFlushIfNeeded() {
        guard !isFlushScheduled else { return }
        guard hasLibraryWidePending || !pendingIDs.isEmpty else { return }
        isFlushScheduled = true
        // Trailing 0.25 s debounce on the main actor.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            self?.flush()
        }
    }

    /// Emit the coalesced notification for everything noted since the last flush.
    /// Idempotent: a flush with nothing pending posts nothing.
    private func flush() {
        isFlushScheduled = false
        guard hasLibraryWidePending || !pendingIDs.isEmpty else { return }

        let ids = hasLibraryWidePending ? [] : pendingIDs.sorted()
        pendingIDs.removeAll(keepingCapacity: true)
        hasLibraryWidePending = false

        NotificationCenter.default.post(
            name: .meetingCaptureArtifactsDidChange,
            object: nil,
            userInfo: [CaptureLibraryChange.affectedTranscriptIDsKey: ids]
        )
    }
}
