import Foundation

@MainActor
func testLiveMeetingAgentPublisher() async {
    await runSuite("Live sharing drops old audio, isolates tracks and follows each stop independently") {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("live-publisher-\(UUID())")
        let folder = root.appendingPathComponent("LiveMeetings.noindex")
        let first = UUID(), second = UUID()
        let grant = UUID()
        do {
            try manager.createDirectory(at: root, withIntermediateDirectories: false)
            defer {
                if root.deletingLastPathComponent().standardizedFileURL.path == manager.temporaryDirectory.standardizedFileURL.path {
                    try? manager.removeItem(at: root)
                }
            }
            let publisher = LiveMeetingAgentPublisher { root }
            let tracks = LiveMeetingCaptionTracks(epoch: 2, microphone: "mic", system: "call")
            assertNil(tracks.destination(for: .microphone, admittedAt: 1), "drop pre-consent conversion")
            assertNil(tracks.destination(for: .system, admittedAt: 1))
            assertEqual(tracks.destination(for: .microphone, admittedAt: 2), "mic")
            assertEqual(tracks.destination(for: .system, admittedAt: 2), "call")
            let micOnly = LiveMeetingCaptionTracks(epoch: 3, microphone: "mic", system: nil)
            assertNil(micOnly.destination(for: .system, admittedAt: 3))
            publisher.receive(recording: first, track: .microphone, text: "Before consent", committed: true)
            await publisher.drain()
            assertFalse(manager.fileExists(atPath: folder.path))

            publisher.start(recording: first, consent: grant, capturesSystemAudio: false)
            publisher.receive(recording: first, track: .microphone, text: "  In\n person   ", committed: true)
            publisher.receive(recording: first, track: .system, text: "No system track", committed: true)
            publisher.receive(recording: first, track: .microphone, text: "Draft", committed: false)
            publisher.stop(recording: first)
            await publisher.drain()
            let directory = try LiveTranscriptDirectory(root, create: false)
            let a = try directory.load(UUID.self, "current")
            assertTrue(a != first, "agent ID is independent of telemetry")
            let snapshot = try directory.load(LiveTranscriptSnapshot.self, a.uuidString + ".json")
            assertEqual(snapshot.status, .transcribing)
            assertEqual(snapshot.tentative, "You: Draft")
            let log = folder.appendingPathComponent(a.uuidString + ".txt")
            assertEqual(try String(contentsOf: log, encoding: .utf8), "You: In person\n")

            publisher.start(recording: second, consent: grant, capturesSystemAudio: true)
            publisher.receive(recording: first, track: .microphone, text: "Late", committed: true)
            publisher.receive(recording: second, track: .system, text: "Old draft", committed: false)
            publisher.receive(recording: second, track: .microphone, text: "Question", committed: true)
            publisher.receive(recording: second, track: .system, text: "Answer", committed: true)
            let saved = StyledMeetingTranscript(url: root.appendingPathComponent("Exact.md"), title: "Exact", captureID: UUID())
            publisher.resolve(recording: first, savedMeeting: saved)
            await publisher.drain()
            let b = try directory.load(UUID.self, "current")
            assertTrue(b != a)
            let final = try directory.load(LiveTranscriptSnapshot.self, a.uuidString + ".json")
            assertEqual(final.captureID, saved.captureID)
            assertEqual(final.filename, "Exact.md")
            assertTrue(final.tentative.isEmpty)
            assertFalse(manager.fileExists(atPath: log.path))
            let secondLog = folder.appendingPathComponent(b.uuidString + ".txt")
            assertEqual(try String(contentsOf: secondLog, encoding: .utf8), "You: Question\nOthers: Answer\n")
            let openLog = try FileHandle(forReadingFrom: secondLog)
            defer { try? openLog.close() }
            try openLog.seekToEnd()
            publisher.receive(recording: second, track: .system, text: "Discard", committed: true)
            publisher.resolve(recording: second, savedMeeting: nil)
            await publisher.drain()
            assertTrue((try openLog.readToEnd() ?? Data()).isEmpty, "discard must not publish pending speech")
            assertFalse(manager.fileExists(atPath: secondLog.path))

            publisher.start(recording: second, consent: grant, capturesSystemAudio: true)
            publisher.receive(recording: second, track: .microphone, text: "Pending", committed: false)
            publisher.revoke()
            await publisher.drain()
            let files = try manager.contentsOfDirectory(atPath: folder.path)
            assertTrue(files.allSatisfy { $0 == "current" }, "revoke clears pending, stopped and saved references")
        } catch {
            assertTrue(false, "live publisher fixture could not be read")
        }
    }
}
