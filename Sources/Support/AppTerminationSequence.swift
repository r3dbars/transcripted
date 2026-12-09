import Foundation

/// The order of the app's async Quit cleanup, once AppKit has been told
/// `.terminateLater`.
///
/// Dictation goes first. If it can't promise its audio is saved, Quit is
/// refused: cleanup admission resets so a later Quit can try again, every
/// pending request gets `false`, and nothing else shuts down. Writing goes
/// next. A failed final flush can stay failed (an offline or unwritable
/// library fills the bounded journal), so it asks instead of refusing every
/// Quit, logout and update forever: Quit goes on only when
/// `confirmQuitWithoutSavingWriting` says so. Otherwise the meeting is
/// prepared, names just given on Speakers finish saving, deletes still in
/// their Undo window become permanent (their kept audio removed), app state shuts
/// down, the persistent dictation input is restored, and buffered local
/// events are flushed, all before AppKit hears `true`.
///
/// `TranscriptedAppDelegate.applicationShouldTerminate` builds the steps from
/// the real controllers.
@MainActor
enum AppTerminationSequence {
    struct Steps {
        var finishDictationForTermination: @MainActor () async -> Bool
        var finishWritingForTermination: @MainActor () async -> Bool = { true }
        /// Writing's last entry has no durable owner. True quits anyway.
        var confirmQuitWithoutSavingWriting: @MainActor () async -> Bool = { false }
        var resetCleanupAdmission: @MainActor () -> Void
        var prepareMeetingForTermination: @MainActor () async -> Void
        /// Names given on Speakers' "Who spoke?" cards that are still saving.
        var finishSpeakerReviewSaves: @MainActor () async -> Void = {}
        /// Meetings and dictations deleted moments ago, still offering Undo.
        var finishPendingDeletes: @MainActor () async -> Void = {}
        var shutDownAppState: @MainActor () -> Void
        var stopAndRestorePersistentInput: @MainActor () async -> Void
        var flushLocalEvents: @MainActor () async -> Void
        var markCleanupFinished: @MainActor () -> Void
        var replyToPendingRequests: @MainActor (_ shouldTerminate: Bool) -> Void
    }

    /// Returns whether Quit went ahead.
    @discardableResult
    static func run(_ steps: Steps) async -> Bool {
        guard await steps.finishDictationForTermination() else {
            // An unresolved audio checkpoint may be the only copy of this
            // recording. Leave stop/finalization in flight and let a later
            // Quit re-enter after replying to every pending request.
            steps.resetCleanupAdmission()
            steps.replyToPendingRequests(false)
            return false
        }
        if await steps.finishWritingForTermination() == false {
            guard await steps.confirmQuitWithoutSavingWriting() else {
                steps.resetCleanupAdmission()
                steps.replyToPendingRequests(false)
                return false
            }
        }
        await steps.prepareMeetingForTermination()
        await steps.finishSpeakerReviewSaves()
        await steps.finishPendingDeletes()
        steps.shutDownAppState()
        await steps.stopAndRestorePersistentInput()
        await steps.flushLocalEvents()
        steps.markCleanupFinished()
        steps.replyToPendingRequests(true)
        return true
    }
}
