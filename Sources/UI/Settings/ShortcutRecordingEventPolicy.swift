import Foundation

/// Local event monitors see every app window. Recording belongs only to the
/// window that opened the recorder, including its modifier press/release pair.
enum ShortcutRecordingEventPolicy {
    enum Action: Equatable {
        case record
        case passAndClearPending
        case stopAndPass
    }

    static func action(owner: ObjectIdentifier?, eventWindow: ObjectIdentifier?, ownerVisible: Bool) -> Action {
        guard let owner, ownerVisible else { return .stopAndPass }
        return eventWindow == owner ? .record : .passAndClearPending
    }

    /// The live shortcuts step aside only while a row records and its
    /// Settings window is the key window, so the pressed keys reach the
    /// recorder. Anywhere else they keep working.
    static func pausesLiveShortcuts(isRecording: Bool, ownerIsKey: Bool) -> Bool {
        isRecording && ownerIsKey
    }
}
