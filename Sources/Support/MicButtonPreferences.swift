import Carbon
import Foundation

/// Which device's button controls dictation.
enum MicButtonChoice: Hashable, Sendable {
    /// Any DJI mic, through its receiver or paired by itself.
    case automatic
    case device(vendorID: Int, productID: Int)

    var storedValue: String {
        switch self {
        case .automatic: return "automatic"
        case let .device(vendorID, productID): return "\(vendorID):\(productID)"
        }
    }

    init(storedValue: String?) {
        let parts = (storedValue ?? "").split(separator: ":").compactMap { Int($0) }
        self = parts.count == 2 ? .device(vendorID: parts[0], productID: parts[1]) : .automatic
    }
}

/// How many quick taps. There is no "hold": DJI receivers send the press and
/// its release together, however long the button is held.
enum MicButtonTaps: Int, CaseIterable, Sendable {
    case single = 1
    case double
    case triple
    case quadruple
}

/// What the user picked for a number of taps.
enum MicButtonCommand: Hashable, Sendable {
    case dictation
    case send
    case undo
    /// Skydive's own default shortcut in the ChatGPT app. Someone who changed
    /// it there records theirs as a `.shortcut`.
    case skydive
    case shortcut(PhysicalDictationTriggerBinding)
    case openApp(bundleID: String, name: String)
    case nothing

    var isShortcut: Bool {
        if case .shortcut = self { return true }
        return false
    }

    static let skydiveShortcut = PhysicalDictationTriggerBinding(
        keyCode: UInt32(kVK_Space),
        modifiers: PhysicalDictationTriggerModifiers.control
    )

    var storedValue: String {
        switch self {
        case .dictation: return "dictation"
        case .send: return "send"
        case .undo: return "undo"
        case .skydive: return "skydive"
        case let .shortcut(binding): return "shortcut:\(binding.keyCode):\(binding.modifiers)"
        case let .openApp(bundleID, name): return "app:\(bundleID):\(name)"
        case .nothing: return "nothing"
        }
    }

    init?(storedValue: String) {
        let parts = storedValue.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        switch parts[0] {
        case "dictation": self = .dictation
        case "send": self = .send
        case "undo": self = .undo
        case "skydive": self = .skydive
        case "nothing": self = .nothing
        case "shortcut":
            guard parts.count == 3, let keyCode = UInt32(parts[1]), keyCode < 128,
                  let modifiers = UInt32(parts[2]) else { return nil }
            self = .shortcut(PhysicalDictationTriggerBinding(
                keyCode: keyCode, modifiers: modifiers & PhysicalDictationTriggerModifiers.all
            ))
        case "app":
            guard parts.count == 3, !parts[1].isEmpty else { return nil }
            self = .openApp(bundleID: parts[1], name: parts[2])
        default: return nil
        }
    }
}

/// The command for each number of taps.
struct MicButtonCommands: Equatable, Sendable {
    static let defaults = MicButtonCommands(byTaps: [
        .single: .dictation, .double: .send, .triple: .undo, .quadruple: .skydive,
    ])

    private var byTaps: [MicButtonTaps: MicButtonCommand]

    subscript(taps: MicButtonTaps) -> MicButtonCommand {
        get { byTaps[taps] ?? .nothing }
        set { byTaps[taps] = newValue }
    }

    /// The most taps that do anything. Counting stops there, so that one acts
    /// right away instead of waiting to see if another tap comes.
    var mostTaps: MicButtonTaps {
        MicButtonTaps.allCases.last { self[$0] != .nothing } ?? .single
    }
}

/// "Mic button": a wireless mic's button controls dictation. Off until the
/// user turns it on, because it takes that button away from the Mac's volume
/// and may need Input Monitoring.
enum MicButtonPreferences {
    static let enabledKey = "micButtonDictationEnabled"
    static let choiceKey = "micButtonDictationDevice"
    static func commandKey(_ taps: MicButtonTaps) -> String { "micButtonCommand\(taps.rawValue)" }

    static func isEnabled(userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.bool(forKey: enabledKey)
    }

    static func setEnabled(_ enabled: Bool, userDefaults: UserDefaults = .standard) {
        userDefaults.set(enabled, forKey: enabledKey)
    }

    static func choice(userDefaults: UserDefaults = .standard) -> MicButtonChoice {
        MicButtonChoice(storedValue: userDefaults.string(forKey: choiceKey))
    }

    static func setChoice(_ choice: MicButtonChoice, userDefaults: UserDefaults = .standard) {
        userDefaults.set(choice.storedValue, forKey: choiceKey)
    }

    static func commands(userDefaults: UserDefaults = .standard) -> MicButtonCommands {
        var commands = MicButtonCommands.defaults
        for taps in MicButtonTaps.allCases {
            if let saved = userDefaults.string(forKey: commandKey(taps)).flatMap(MicButtonCommand.init(storedValue:)) {
                commands[taps] = saved
            }
        }
        return commands
    }

    static func setCommand(_ command: MicButtonCommand, for taps: MicButtonTaps, userDefaults: UserDefaults = .standard) {
        userDefaults.set(command.storedValue, forKey: commandKey(taps))
    }
}
