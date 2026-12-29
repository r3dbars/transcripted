import XCTest
@testable import TranscriptedCore

final class RetainedAudioInputSnapshotTests: XCTestCase {
    /// A private WAV converts into the transcript's library folder, which can
    /// happen while the other track is still being copied.
    func testFollowsATrackThatConvertsIntoTheLibraryMidCopy() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let pending = root.appendingPathComponent("private", isDirectory: true)
        let archive = root.appendingPathComponent("audio/Meeting_audio", isDirectory: true)
        for folder in [pending, archive] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { try? fm.removeItem(at: root) }
        let transcript = root.appendingPathComponent("Meeting.md")
        try "# Meeting\n".write(to: transcript, atomically: true, encoding: .utf8)
        let mic = pending.appendingPathComponent("microphone.wav")
        let system = pending.appendingPathComponent("system_audio.wav")
        try Data([1]).write(to: mic)
        try Data([2]).write(to: system)

        let snapshot = try RetainedAudioInputSnapshot.prepareSynchronously(
            microphoneURL: mic, systemURL: system,
            scratchRoot: root.appendingPathComponent("scratch", isDirectory: true), replacementURL: transcript,
            sourceDidOpen: { opened in
                guard opened.lastPathComponent == "system_audio.wav" else { return }
                try? Data([3]).write(to: archive.appendingPathComponent("microphone.m4a"))
                try? fm.removeItem(at: mic)
            }
        )
        let copied = try XCTUnwrap(snapshot.microphoneURL)
        XCTAssertEqual(copied.lastPathComponent, "microphone.m4a")
        XCTAssertEqual(try Data(contentsOf: copied), Data([3]))
        XCTAssertEqual(try Data(contentsOf: snapshot.systemURL), Data([2]))
    }
}
