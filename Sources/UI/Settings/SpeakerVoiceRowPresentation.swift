import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

// MARK: - Play / pause button presentation

/// Drives the circular play/pause toggle on a voice row. The toggle itself is a
/// thin renderer over `SpeakerClipPlayback`, which already guarantees only one
/// clip plays at a time; this helper only decides what the button should look
/// and read like for a given (hasClip, isPlaying) pair.
enum SpeakerClipPlaybackPresentation {
    static let playSymbol = "play.fill"
    static let pauseSymbol = "pause.fill"

    /// SF Symbol name for the toggle: a pause glyph while this row's clip plays,
    /// otherwise the play glyph.
    static func symbolName(isPlaying: Bool) -> String {
        isPlaying ? pauseSymbol : playSymbol
    }

    /// Whether the row should render its "currently playing" highlight. Only a
    /// row that actually has a clip *and* is playing lights up, so with many
    /// rows on screen the active one stays unambiguous.
    static func isActiveHighlight(hasClip: Bool, isPlaying: Bool) -> Bool {
        hasClip && isPlaying
    }

    static func accessibilityLabel(isPlaying: Bool) -> String {
        isPlaying ? "Pause voice sample" : "Play voice sample"
    }

    static func helpText(hasClip: Bool, isPlaying: Bool) -> String {
        guard hasClip else { return "No voice clip was saved for this speaker" }
        return isPlaying ? "Pause this voice sample" : "Play a short clip of this voice"
    }
}

// MARK: - Everyone row rename

/// What the Everyone row's name box shows once a rename save finishes.
enum SpeakerEveryoneRenamePolicy {
    static let saveFailedMessage = "Couldn't save the name."

    struct NameBox: Equatable {
        let isOpen: Bool
        let draft: String
        let errorMessage: String?
    }

    /// A saved rename closes the card only if its draft has not changed while
    /// saving. Later edits stay open for another submit. A failed save keeps
    /// the current draft open and explains the failure.
    static func nameBox(afterSave didSave: Bool, typed: String, submitted: String) -> NameBox {
        didSave
            ? NameBox(isOpen: typed != submitted, draft: typed, errorMessage: nil)
            : NameBox(isOpen: true, draft: typed, errorMessage: saveFailedMessage)
    }

    /// Return renames only a non-blank name, and only when no save for this
    /// card is still running (a slow transcript rewrite keeps the card open).
    static func acceptsSubmit(typed: String, saveInFlight: Bool) -> Bool {
        !saveInFlight && !typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

// MARK: - Overflow (three-dots) menu

enum SpeakerVoiceRowMenuPolicy {
    /// Error copy to surface when a delete request did not actually remove the
    /// speaker. Returns `nil` on success so callers never show a false error,
    /// and never let a failed delete silently no-op.
    static func deleteErrorMessage(didDelete: Bool) -> String? {
        didDelete ? nil : "Couldn't delete this voice. The speaker may still be saved — try again."
    }

    /// The badge on a likely duplicate: "Same as Marcus?", which opens the
    /// merge confirm. First name only; an unnamed match is "another voice".
    static func sameAsTitle(for name: String?) -> String {
        let first = name?.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace }).first.map(String.init)
        guard let first, !first.isEmpty else { return "Same as another voice?" }
        return "Same as \(first)?"
    }
}

// MARK: - Name autocomplete data source

/// Builds the suggestion list that feeds the "Who is this?" autocomplete. Reuses
/// the same `SpeakerNameChoice` shape that the post-meeting naming sheet
/// passes into `SpeakerNameSelectionPolicy`, so the two surfaces match new
/// speakers the same way.
enum SpeakerNameSuggestionSource {
    /// Returns one identity option per *named* profile, excluding the voice
    /// currently being named (a voice should never suggest itself). Profiles
    /// with a blank/whitespace-only display name are skipped because they offer
    /// nothing to autocomplete to.
    static func options(
        from profiles: [SpeakerProfile],
        excluding excludedId: UUID?
    ) -> [SpeakerNameChoice] {
        profiles.compactMap { profile in
            guard profile.id != excludedId else { return nil }
            let name = profile.displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !name.isEmpty else { return nil }
            return SpeakerNameChoice(
                id: profile.id,
                displayName: name,
                callCount: profile.callCount
            )
        }
    }
}
