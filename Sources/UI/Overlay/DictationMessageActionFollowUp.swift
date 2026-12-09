// DictationMessageActionFollowUp.swift
// What the island does once a dictation message's button has run.

/// Pressing a message's button clears the message, so the island falls back
/// to "Writing" until the action shows something of its own. Most actions
/// do: a retry or a transcribe starts work (often after an async wait) and
/// shows its own state when it gets there, and that "Writing" covers the
/// wait. An action that hands off to another window and shows nothing next
/// (Open microphone settings) says so when its message is shown, and the
/// island closes once the handler returns, unless the handler already put
/// something else up.
enum DictationMessageActionFollowUp {
    static func closesIsland(
        actionShowsNothingNext: Bool,
        stillOnClearedMessage: Bool
    ) -> Bool {
        actionShowsNothingNext && stillOnClearedMessage
    }
}
