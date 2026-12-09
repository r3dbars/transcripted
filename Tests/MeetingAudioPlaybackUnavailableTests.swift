// Promise: a kept meeting recording that opens but holds no audio (only a
// file header) shows as unavailable after Play, the same as a file that won't
// open at all. It never sits in a silent paused state that Play can't leave.
// The file is a real header-only WAV; nothing plays to the speakers.

import AVFoundation
import Foundation

@MainActor
func testMeetingAudioPlaybackUnavailable() async {
    await runSuite("Play on a header-only meeting recording marks it unavailable instead of pausing silently") { @MainActor in
        let fm = FileManager.default
        let folder = fm.temporaryDirectory
            .appendingPathComponent("UnavailablePlayback-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: folder) }
        let wav = folder.appendingPathComponent("system_audio.wav")
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
            // Opening for writing and never writing leaves a header-only WAV.
            _ = try AVAudioFile(forWriting: wav, settings: format.settings)
        } catch {
            assertTrue(false, "could not create the header-only fixture: \(error)")
            return
        }

        let attachment = MeetingAudioAttachment(directoryURL: folder, urls: [wav])
        let playback = MeetingAudioPlayback()
        defer { playback.stop() }

        playback.toggle(attachment)
        let settled = await waitForPlaybackOutcome { !playback.isLoading }
        assertTrue(settled, "the open should finish")

        assertTrue(playback.isUnavailable(attachment), "an empty recording should be marked unavailable")
        assertEqual(playback.buttonTitle(for: attachment), "Unavailable", "the play button should say so")
        assertFalse(playback.isPlaying, "nothing can be playing")
        assertFalse(playback.isPaused, "it should not sit paused on audio that can never play")
        assertFalse(playback.isActive(attachment), "no silent player should stay loaded for it")
    }
}

/// Waits for an outcome, giving up after a generous number of short sleeps.
/// Callers assert on the outcome, never on elapsed time.
@MainActor
private func waitForPlaybackOutcome(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<5_000 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
    return condition()
}
