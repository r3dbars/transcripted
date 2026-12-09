import CryptoKit
import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

/// Remembers, in the meeting's `.meta` sidecar, that `title:` is the
/// "Meeting with <names>" title the restyle made from the speaker names. A
/// speaker review that later renames one of those voices rewrites the body
/// but not `title:`; the next restyle (even after a relaunch) asks this to
/// tell the app's own now-stale title (rebuilt from the current names) from
/// one a person or a calendar gave (kept). Only a short hash of the title is
/// stored, never the title or a name. A meeting with no sidecar (or a
/// library moved without its `.meta` folder) keeps its title, as before.
enum MeetingRuleTitleMemory {
    /// Notes that the restyle just generated `title` for the transcript at
    /// `transcriptURL` from its speaker names. Best effort.
    static func remember(_ title: String, values: [String: String], transcriptURL: URL) {
        guard let captureID = TranscriptFrontmatter.captureID(in: values) else { return }
        MeetingMetadataSidecar.setRuleTitleHash(hash(of: title), forTranscript: transcriptURL, captureID: captureID)
    }

    /// True when `savedTitle` is the names title this app made for the
    /// meeting, nobody renamed it since (`title_set_by_user`), and the names
    /// it came from have changed (`currentNamedRuleTitle` is the rule's names
    /// title for the file today, or nil when no remote speaker has a name).
    static func isStale(
        savedTitle: String?,
        values: [String: String],
        currentNamedRuleTitle: String?,
        transcriptURL: URL
    ) -> Bool {
        guard let savedTitle, !savedTitle.isEmpty,
              values[MeetingTitlesKeys.titleSetByUser] != "true",
              let captureID = TranscriptFrontmatter.captureID(in: values),
              let remembered = MeetingMetadataSidecar.read(forTranscript: transcriptURL, captureID: captureID)?.ruleTitleHash,
              remembered == hash(of: savedTitle) else { return false }
        let saved = MeetingTitlesKeys.normalizedTitle(savedTitle)
        return currentNamedRuleTitle.map(MeetingTitlesKeys.normalizedTitle) != saved
    }

    /// The first 12 hex digits of a SHA-256 over the normalized title.
    static func hash(of title: String) -> String {
        let digest = SHA256.hash(data: Data(MeetingTitlesKeys.normalizedTitle(title).utf8))
        return digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }
}
