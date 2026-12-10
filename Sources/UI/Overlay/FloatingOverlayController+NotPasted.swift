// FloatingOverlayController+NotPasted.swift
// What a "didn't paste" notice carries, and how long it stays.

import Foundation

extension FloatingOverlayController {
    struct NotPastedNotice {
        /// A take that didn't paste closes after this long (held while the
        /// pointer is on the island), with a ring on Dismiss.
        static let dismissSeconds: Double = 15

        let text: String
        let actionTitle: String
        let hint: String?
        let watchesForManualPaste: Bool
        var dismissSeconds: Double? = NotPastedNotice.dismissSeconds
        let action: () -> Void
    }
}
