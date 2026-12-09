import Foundation

/// Esc is a global key: people press it to close an autocomplete or leave an
/// edit box while dictating hands-free. A single stray press used to throw
/// away the whole take with no sound and no undo. So once real audio has been
/// captured for a while, the first Esc only asks, and a second Esc inside the
/// confirm window discards.
enum DictationEscapeCancelPolicy {
    enum Decision: Equatable {
        case cancel
        case askToConfirm
    }

    /// Takes shorter than this cancel on the first Esc; there is little to lose.
    static let instantCancelLimitSeconds: Double = 5
    /// A second Esc inside this window confirms the discard.
    static let confirmWindowSeconds: Double = 3
    /// What VoiceOver announces.
    static let confirmNotice = "Press Esc again to discard"
    /// The same ask in the island's right wing, where the timer was.
    static let confirmWingNotice = "Esc again to discard"

    /// `capturedSeconds` is nil before the mic has started recording.
    /// `secondsSinceFirstPress` is nil when no earlier Esc is waiting on a confirm.
    static func decision(capturedSeconds: Double?, secondsSinceFirstPress: Double?) -> Decision {
        guard let capturedSeconds, capturedSeconds >= instantCancelLimitSeconds else { return .cancel }
        if let secondsSinceFirstPress, secondsSinceFirstPress >= 0, secondsSinceFirstPress <= confirmWindowSeconds {
            return .cancel
        }
        return .askToConfirm
    }

    /// What Esc (or the island's cancel) does to the session itself.
    enum SessionAction: Equatable {
        /// No take is running: just close the message on screen.
        case dismissMessage
        /// ⌘V already went to the target and the paste is being confirmed.
        /// People press Esc right then to close an autocomplete; the words are
        /// in, so the take is kept and saved like any other. Auto Enter
        /// stands down for it, though: the cancel key never sends a message.
        case keepTake
        case cancel
    }

    static func sessionAction(isDictating: Bool, pasteSentForThisTake: Bool) -> SessionAction {
        guard isDictating else { return .dismissMessage }
        return pasteSentForThisTake ? .keepTake : .cancel
    }

    /// Whether Auto Enter may still press send for `sessionID`. A take Esc
    /// kept (`escKeptSessionID`) is saved, but the user pressed the cancel
    /// key, so Return (or ⌘Return) never goes out after it.
    static func allowsAutoEnter(sessionID: UUID, escKeptSessionID: UUID?) -> Bool {
        escKeptSessionID != sessionID
    }
}
