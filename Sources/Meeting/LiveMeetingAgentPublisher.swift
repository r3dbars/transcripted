import Foundation

/// Receives only the caption events accepted by the current recognizers.
/// Never copy the island's history: it can include speech from before consent.
@MainActor
final class LiveMeetingAgentPublisher {
    private let storage: Storage
    private var grants: [UUID: UUID] = [:]
    private var active: UUID?
    private var capturesSystemAudio = false
    private var pending = ""
    private var drafts: [LiveMeetingTrack: String] = [:]
    private var flushTask: Task<Void, Never>?

    /// All private storage operations run on this queue.
    /// A synchronous enqueue preserves ordering across stop, revoke and restart.
    private final class Storage: @unchecked Sendable {
        let queue = DispatchQueue(label: "Transcripted.live-meeting-agent", qos: .utility)
        private var writer: LiveTranscriptWriter?

        init(root: @escaping @Sendable () -> URL) {
            queue.async {
                let writer = LiveTranscriptWriter(supportRoot: root())
                writer.sweepAbandoned()
                self.writer = writer
            }
        }

        func enqueue(_ operation: @escaping @Sendable (LiveTranscriptWriter) throws -> Void) {
            queue.async {
                // Optional live sharing fails closed. Never log an error
                // containing a private filename, or interrupt recording.
                if let writer = self.writer { try? operation(writer) }
            }
        }
    }

    init(root: @escaping @Sendable () -> URL) {
        storage = Storage(root: root)
    }

    func start(recording: UUID, consent: UUID, capturesSystemAudio: Bool) {
        guard grants[recording] == nil else { return }
        // The app's own recording identity can appear in diagnostics. Never
        // reuse it as the ID handed to another process.
        let id = UUID()
        grants[recording] = id
        active = id
        self.capturesSystemAudio = capturesSystemAudio
        storage.enqueue { try $0.begin(sessionID: id, consent: consent) }
    }

    func receive(recording: UUID, track: LiveMeetingTrack, text: String, committed: Bool) {
        guard let active, grants[recording] == active, track == .microphone || capturesSystemAudio else { return }
        let words = LiveMeetingCaptionLog.clean(text)
        if committed {
            drafts[track] = nil
            if !words.isEmpty {
                pending += "\(LiveMeetingCaptionLog.label(track)): \(words)\n"
            }
        } else {
            drafts[track] = words.isEmpty ? nil : words
        }
        guard flushTask == nil else { return }
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    private func flush() {
        guard let active, flushTask != nil else { return }
        flushTask?.cancel()
        flushTask = nil
        let text = pending
        pending = ""
        let tentative = LiveMeetingTrack.allCases.compactMap { track in
            drafts[track].map { "\(LiveMeetingCaptionLog.label(track)): \($0)" }
        }.joined(separator: "\n")
        storage.enqueue { try $0.append(sessionID: active, text: text, tentative: tentative) }
    }

    func stop(recording: UUID) {
        guard let active, grants[recording] == active else { return }
        flush()
        self.active = nil
        drafts = [:]
        storage.enqueue { try $0.finish(sessionID: active) }
    }

    func resolve(recording: UUID, savedMeeting: StyledMeetingTranscript?) {
        guard let id = grants.removeValue(forKey: recording) else { return }
        // A discard or recognition failure must never publish pending drafts.
        if active == id { clearPending() }
        guard let savedMeeting, let captureID = savedMeeting.captureID else {
            storage.enqueue { $0.discard(sessionID: id) }
            return
        }
        let filename = savedMeeting.url.lastPathComponent
        storage.enqueue { try $0.complete(sessionID: id, filename: filename, captureID: captureID) }
    }

    private func clearPending() {
        flushTask?.cancel()
        flushTask = nil
        active = nil
        pending = ""
        drafts = [:]
    }

    func revoke() {
        clearPending()
        grants.removeAll()
        storage.enqueue { $0.revoke() }
    }

    func drain() async {
        flush()
        await withCheckedContinuation { continuation in
            storage.queue.async { continuation.resume() }
        }
    }
}
