// Promise: clicking a transcript time on a meeting that isn't playing shows
// that meeting loading from that time right away, and pressing Play while its
// file opens only pauses that start; it never restarts the meeting at 0:00.
// The audio file never exists here, so the open can't finish; the suite stops
// playback before it would.

import Foundation

@MainActor
func testMeetingAudioPlaybackRowTime() async {
    runSuite("A transcript time clicked on an idle meeting shows it loading from that time") {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("RowTimePlayback-\(UUID().uuidString)", isDirectory: true)
        let attachment = MeetingAudioAttachment(
            directoryURL: folder,
            urls: [folder.appendingPathComponent("system_audio.wav")]
        )
        let playback = MeetingAudioPlayback()
        defer { playback.stop() }

        playback.play(attachment, from: 42)

        assertTrue(playback.isActive(attachment), "the clicked meeting should be the active one while its file opens")
        assertTrue(playback.isLoading, "the play button should show the meeting loading")
        assertTrue(playback.isPlaying, "the click asked to play")
        assertEqual(playback.currentPlaybackTime(for: attachment), 42, "the playhead should sit on the clicked time")

        playback.toggle(attachment)

        assertTrue(playback.isActive(attachment), "Play while loading should keep the same meeting, not start it over")
        assertTrue(playback.isPaused, "Play while loading should pause the pending start")
        assertEqual(playback.currentPlaybackTime(for: attachment), 42, "the pending start should stay at the clicked time, not 0:00")
    }
}
