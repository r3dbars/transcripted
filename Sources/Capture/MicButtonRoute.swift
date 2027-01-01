// MicButtonRoute.swift
// What the command behind a tap does, given what dictation is doing right now,
// and when a dictation can still be undone. Pure.

import ApplicationServices
import Foundation

enum MicButtonRoute {
    enum Phase: String, Sendable {
        /// No take is running.
        case idle
        /// Recording, or opening the mic.
        case listening
        /// Stopped, and still being transcribed, pasted or saved.
        case finishing
    }

    /// What was going on at one point in a group of taps.
    struct Moment: Equatable {
        let phase: Phase
        /// The running take, or the last one when idle.
        let sessionID: UUID
        let frontmostPID: Int32?
    }

    enum DictationAction: String, Equatable, Sendable {
        case toggleDictation = "toggle_dictation"
        /// Stop, paste, then press Return.
        case stopThenSend = "stop_then_send"
        /// The words aren't in yet: press Return once they are. Pressing it
        /// now would send the message without them.
        case sendWhenPasted = "send_when_pasted"
        /// The take finished while the taps were being counted.
        case sendThisTake = "send_this_take"
        case undoThisTake = "undo_this_take"
        case send
        /// Same as Esc: a short take goes, a longer one asks first.
        case discardTake = "discard_take"
        case undoWhenPasted = "undo_when_pasted"
        case undoLastDictation = "undo_last_dictation"
    }

    enum Action: Equatable, Sendable {
        case dictation(DictationAction)
        /// These do the same thing whatever dictation is doing.
        case pressShortcut(PhysicalDictationTriggerBinding)
        case openApp(bundleID: String)

        /// For the local log: which kind, never which keys or app.
        var logName: String {
            switch self {
            case let .dictation(action): return action.rawValue
            case .pressShortcut: return "press_shortcut"
            case .openApp: return "open_app"
            }
        }
    }

    /// Counting taps takes up to half a second, and a take can end, fail or
    /// start in that time. So the taps mean what they meant when they began,
    /// and do nothing if that's gone: a double tap for one take must never
    /// send something else.
    static func action(_ command: MicButtonCommand, began: Moment, now: Moment) -> Action? {
        let sameTake = began.sessionID == now.sessionID
        switch command {
        case .dictation:
            let wasListening = began.phase == .listening
            guard wasListening == (now.phase == .listening), sameTake || !wasListening else { return nil }
            return .dictation(.toggleDictation)
        case .send:
            // Once a take is stopping, its app is settled. Before that, words
            // and Return go to whatever is in front, so that can't change.
            guard sameTake, began.phase == .finishing || began.frontmostPID == now.frontmostPID else { return nil }
            if began.phase == .idle { return now.phase == .idle ? .dictation(.send) : nil }
            switch now.phase {
            case .idle: return .dictation(.sendThisTake)
            case .listening: return .dictation(.stopThenSend)
            case .finishing: return .dictation(.sendWhenPasted)
            }
        case .undo:
            guard sameTake, began.phase != .idle || now.phase == .idle else { return nil }
            switch now.phase {
            case .idle: return .dictation(began.phase == .idle ? .undoLastDictation : .undoThisTake)
            case .listening: return .dictation(.discardTake)
            case .finishing: return .dictation(.undoWhenPasted)
            }
        case .skydive: return .pressShortcut(MicButtonCommand.skydiveShortcut)
        case let .shortcut(binding):
            guard let pid = began.frontmostPID, pid == now.frontmostPID else { return nil }
            return .pressShortcut(binding)
        case let .openApp(bundleID, _): return .openApp(bundleID: bundleID)
        case .nothing: return nil
        }
    }
}

/// The last dictation that was pasted, for the mic button only. Holds no text.
struct DictationDeliveredTake {
    let sessionID: UUID
    let target: DictationPasteTarget?
    /// The text field the words were seen landing in, when that was provable.
    let confirmedField: AXUIElement?
    /// Keep only the evidence, never the text carried by a fallback outcome.
    enum Insertion {
        case confirmed, unconfirmed, none

        init(_ outcome: TextPasteOutcome) {
            switch outcome {
            case .pasted: self = .confirmed
            case .likelyPasted: self = .unconfirmed
            case .copied, .failed: self = .none
            }
        }
    }
    let insertion: Insertion
    /// Return was pressed after it, so ⌘Z can't take it back.
    var sent: Bool
    /// The Mac's count of key and mouse presses right after ⌘V went out.
    let inputCount: UInt32
    var undone = false

    /// ⌘Z undoes whatever the app did last. That is the dictation only in the
    /// app it went to, with nothing typed or clicked since the paste. A click
    /// can move to another text field without changing apps.
    func canUndo(frontmostPID: Int32?, inputCount: UInt32, focusedPID: pid_t, focusedField: AXUIElement?) -> Bool {
        insertion == .confirmed && !sent && !undone
            && target?.processIdentifier != nil && target?.processIdentifier == frontmostPID
            && inputCount == self.inputCount
            && DictationAutoSendPolicy.sameDestination(
                targetPID: target?.processIdentifier, focusedPID: focusedPID,
                confirmedField: confirmedField, focusedField: focusedField
            )
    }
}
