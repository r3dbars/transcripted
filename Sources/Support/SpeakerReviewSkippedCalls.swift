import Foundation

/// Calls someone chose to skip in "Name these people". Saved, unlike the
/// per-voice Skip, so a skipped call stays skipped after a restart; its
/// voices stay reachable under Everyone.
enum SpeakerReviewSkippedCalls {
    static let defaultsKey = "speakerReviewSkippedCalls"
    private static let limit = 500

    static func key(transcriptId: UUID?, transcriptURL: URL) -> String {
        transcriptId?.uuidString ?? transcriptURL.standardizedFileURL.path
    }

    static func load(defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.stringArray(forKey: defaultsKey) ?? [])
    }

    static func add(_ key: String, defaults: UserDefaults = .standard) {
        var keys = defaults.stringArray(forKey: defaultsKey) ?? []
        guard !keys.contains(key) else { return }
        keys.append(key)
        defaults.set(Array(keys.suffix(limit)), forKey: defaultsKey)
    }
}

extension Notification.Name {
    /// Posted on the main thread after the Speakers page reloads what still
    /// needs a name (a voice named, merged, deleted or a call skipped).
    /// Meeting audio set to "Don't keep" listens so it can go once a
    /// meeting's speakers are done.
    static let speakerReviewAnswersDidChange = Notification.Name("Transcripted.SpeakerReviewAnswersDidChange")
}

/// Bumped the moment anything may change which meetings still wait on a
/// speaker answer: a Speakers page edit queued or finished (an Undo merge
/// included), a skipped call, a speaker review opening or closing, work
/// starting or ending. A "Don't keep" deletion is carried out only while no
/// edit is in flight and the generation is the one its decision was made
/// under; otherwise it is dropped and decided again later.
enum SpeakerAnswersGeneration {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var value: UInt64 = 0 // guarded by lock
    nonisolated(unsafe) private static var editsInFlight = 0 // guarded by lock

    static var current: UInt64 { lock.withLock { value } }

    static func bump() {
        lock.withLock { value &+= 1 }
    }

    /// From the moment an edit is queued...
    static func beginEdit() {
        lock.withLock {
            value &+= 1
            editsInFlight += 1
        }
    }

    /// ...until it has run.
    static func endEdit() {
        lock.withLock {
            value &+= 1
            editsInFlight = max(0, editsInFlight - 1)
        }
    }

    /// True while nothing has changed since `generation` and no edit runs.
    static func isUnchanged(since generation: UInt64) -> Bool {
        lock.withLock { editsInFlight == 0 && value == generation }
    }
}
