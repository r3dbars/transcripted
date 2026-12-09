// ClipboardRestoringTextPaster+SavedClipboard.swift
// The clipboard saved before a "press ⌘V" fallback, shared by every paster,
// and put back when the next paste starts. Split out of
// ClipboardRestoringTextPaster.swift.

import AppKit
import Foundation

extension ClipboardRestoringTextPaster {
    /// The user's clipboard from before a paste that fell back to "press ⌘V".
    /// The fallback copy stays on the clipboard for the user; this puts their
    /// own clipboard back when the next paste starts, but only if the clipboard
    /// still holds exactly that fallback copy. Cancelling or dismissing a
    /// fallback never restores it on its own, so the recovery text stays put
    /// until the user starts another paste. Shared by every paster (dictation,
    /// Paste Last, the menu bar) because they all borrow the same clipboard:
    /// a Paste Last right after a fallback must still give it back.
    private static var clipboardSavedBeforeFallback: (restore: PendingClipboardRestore, savedAt: CFAbsoluteTime)?
    /// Drops the save once it is too old to restore, so a fallback snapshot
    /// (up to 64 MiB with an image on the clipboard) isn't held in memory until
    /// some later paste happens to look at it. A restore after the window is
    /// refused anyway, so expiring it early in memory changes nothing the user
    /// sees. Replaced by every new save and cancelled by every restore.
    private static var clipboardSavedBeforeFallbackExpiry: Task<Void, Never>?
    private static var clipboardSavedBeforeFallbackGeneration: UInt64 = 0
    /// How the expiry waits. Tests swap in an instant wait; production sleeps
    /// on the continuous clock, which keeps counting while the Mac sleeps, like
    /// the wall-clock age check in the restore. A save that aged out during
    /// sleep is dropped on wake instead of held for the rest of the window.
    static var clipboardSavedBeforeFallbackExpiryWait: @MainActor (UInt64) async -> Void = { nanoseconds in
        try? await Task.sleep(for: .nanoseconds(Int64(clamping: nanoseconds)), clock: .continuous)
    }

    /// Whether a fallback save is still being held. For tests.
    static var holdsClipboardSavedBeforeFallback: Bool { clipboardSavedBeforeFallback != nil }

    /// Waits for the current expiry to run or be cancelled. For tests.
    static func waitForClipboardSavedBeforeFallbackExpiry() async {
        await clipboardSavedBeforeFallbackExpiry?.value
    }

    private static func clearClipboardSavedBeforeFallback() {
        clipboardSavedBeforeFallback = nil
        clipboardSavedBeforeFallbackGeneration &+= 1
        clipboardSavedBeforeFallbackExpiry?.cancel()
        clipboardSavedBeforeFallbackExpiry = nil
    }

    private static func scheduleClipboardSavedBeforeFallbackExpiry() {
        clipboardSavedBeforeFallbackExpiry?.cancel()
        clipboardSavedBeforeFallbackGeneration &+= 1
        let generation = clipboardSavedBeforeFallbackGeneration
        let wait = clipboardSavedBeforeFallbackExpiryWait
        let nanoseconds = UInt64(TranscriptedConstants.clipboardSavedBeforeFallbackMaxAge * 1_000_000_000)
        clipboardSavedBeforeFallbackExpiry = Task { @MainActor in
            await wait(nanoseconds)
            guard !Task.isCancelled, generation == Self.clipboardSavedBeforeFallbackGeneration else { return }
            Self.clipboardSavedBeforeFallback = nil
            Self.clipboardSavedBeforeFallbackExpiry = nil
        }
    }

    /// Only called right after this paster itself wrote `pending.temporaryString`
    /// as a plain fallback copy. A same-text clipboard someone else wrote is a
    /// user or clipboard-manager copy and must never be restored over later.
    func saveClipboardForNextPaste(_ pending: PendingClipboardRestore) {
        saveClipboardForNextPaste(
            pending.savedItems,
            fallbackText: pending.temporaryString,
            fallbackChangeCount: pending.pasteboard.changeCount,
            pasteboard: pending.pasteboard
        )
    }

    func saveClipboardForNextPaste(
        _ savedItems: PasteboardSnapshot,
        fallbackText: String,
        fallbackChangeCount: Int,
        pasteboard: any ClipboardPasteboard
    ) {
        // A password manager's copy (or any item marked "don't keep") must not
        // come back later, so drop it here. Clearing also stops an older save
        // from outliving this newer fallback.
        guard savedItems.isComplete, !savedItems.containsPrivacyMarker else {
            Self.clearClipboardSavedBeforeFallback()
            return
        }
        Self.clipboardSavedBeforeFallback = (
            restore: PendingClipboardRestore(
                savedItems: savedItems,
                temporaryString: fallbackText,
                temporaryChangeCount: fallbackChangeCount,
                pasteboard: pasteboard
            ),
            savedAt: CFAbsoluteTimeGetCurrent()
        )
        Self.scheduleClipboardSavedBeforeFallbackExpiry()
    }

    /// Puts back the clipboard saved before the last fallback copy, unless the
    /// clipboard changed since (the user copied something, or a clipboard
    /// manager rewrote it) or the save is too old to be what the user expects
    /// back. A changed clipboard is always left alone.
    func restoreClipboardSavedBeforeFallback(on pasteboard: any ClipboardPasteboard) {
        guard let entry = Self.clipboardSavedBeforeFallback,
              Self.isSamePasteboard(entry.restore.pasteboard, pasteboard) else { return }
        Self.clearClipboardSavedBeforeFallback()
        guard CFAbsoluteTimeGetCurrent() - entry.savedAt
            <= TranscriptedConstants.clipboardSavedBeforeFallbackMaxAge else { return }
        let saved = entry.restore
        restoreClipboardSnapshot(
            saved.savedItems,
            matching: saved.temporaryString,
            changeCount: saved.temporaryChangeCount,
            to: saved.pasteboard
        )
    }

    /// NSPasteboard(name:) can hand back a new object for the same system
    /// pasteboard, so match real pasteboards by name.
    private static func isSamePasteboard(
        _ lhs: any ClipboardPasteboard,
        _ rhs: any ClipboardPasteboard
    ) -> Bool {
        if lhs === rhs { return true }
        guard let lhs = lhs as? NSPasteboard, let rhs = rhs as? NSPasteboard else { return false }
        return lhs.name == rhs.name
    }

    /// Copies text for a manual ⌘V on a path that never borrowed the clipboard
    /// (focus moved first, or Accessibility is off), saving the user's clipboard
    /// first so the next paste can put it back. A password we could not read,
    /// a clipboard that changed, or one too large to set aside still refuses;
    /// unreadable exotic types copy the dictation so ⌘V still works.
    func copyTextForManualPaste(
        _ text: String,
        to pasteboard: any ClipboardPasteboard,
        isCurrentOperation: @escaping () -> Bool,
        snapshotRead: ClipboardSnapshotReadContext = .production()
    ) -> ClipboardManualCopyResult {
        let snapshot = snapshotClipboardForPaste(
            from: pasteboard,
            read: snapshotRead,
            isCurrentOperation: isCurrentOperation
        )
        guard isCurrentOperation() else {
            return .refused(.failed("Paste was cancelled.", reason: .cancelled))
        }
        if let refusal = snapshot.refusal {
            return .refused(refusal)
        }
        guard copyTextToClipboard(text, to: pasteboard) else { return .writeFailed }
        saveClipboardForNextPaste(
            snapshot.savedItems,
            fallbackText: text,
            fallbackChangeCount: pasteboard.changeCount,
            pasteboard: pasteboard
        )
        return .copied
    }

    func copyTextForManualPasteUsingSnapshot(
        _ text: String,
        savedItems: PasteboardSnapshot,
        expectedChangeCount: Int,
        to pasteboard: any ClipboardPasteboard,
        isCurrentOperation: @escaping () -> Bool
    ) -> ClipboardManualCopyResult {
        guard isCurrentOperation() else {
            return .refused(.failed("Paste was cancelled.", reason: .cancelled))
        }
        guard pasteboard.changeCount == expectedChangeCount else {
            return .refused(.failed(
                ClipboardSnapshotCause.changed.refusalMessage,
                reason: .clipboardSnapshotIncomplete(.changed)
            ))
        }
        guard copyTextToClipboard(text, to: pasteboard) else { return .writeFailed }
        saveClipboardForNextPaste(
            savedItems,
            fallbackText: text,
            fallbackChangeCount: pasteboard.changeCount,
            pasteboard: pasteboard
        )
        return .copied
    }

    func focusChangedManualCopyOutcome(
        _ result: ClipboardManualCopyResult,
        isCurrentOperation: () -> Bool
    ) -> TextPasteOutcome {
        outcomeForManualCopy(
            result,
            isCurrentOperation: isCurrentOperation,
            copied: .copied(
                "Focus moved before the text could paste. It's on your clipboard — press ⌘V to paste it.",
                reason: .focusChanged
            ),
            writeFailed: .failed(
                "Focus moved, and Transcripted couldn't put the text on your clipboard. It's still saved in your dictation history.",
                reason: .focusChangeClipboardWriteFailed
            )
        )
    }

    func outcomeForManualCopy(
        _ result: ClipboardManualCopyResult,
        isCurrentOperation: () -> Bool,
        copied: TextPasteOutcome,
        writeFailed: TextPasteOutcome
    ) -> TextPasteOutcome {
        guard isCurrentOperation() else {
            return .failed("Paste was cancelled.", reason: .cancelled)
        }
        switch result {
        case .copied:
            return copied
        case .writeFailed:
            return writeFailed
        case .refused(let outcome):
            return outcome
        }
    }
}
