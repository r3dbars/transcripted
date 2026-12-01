import Foundation

/// The Meetings player's playhead alone, published apart from
/// `MeetingAudioPlayback`. Every play button on the page observes the player;
/// only the views that follow the playhead (the open card's transcript and
/// rail, a failed row's scrubber) watch this, so a tick wakes just them.
@MainActor
final class MeetingAudioPlaybackClock: ObservableObject {
    @Published private(set) var time: TimeInterval = 0
    /// Monotonic counter incremented on explicit user jumps (seek, ±15 s skip,
    /// transcript timestamp) so follow-along clears any manual-scroll pause
    /// and scrolls once, without a second duplicate publish.
    private(set) var jumpGeneration: UInt64 = 0

    func publish(_ time: TimeInterval, isExplicitJump: Bool = false) {
        if isExplicitJump {
            jumpGeneration &+= 1
            self.time = time
            return
        }
        if self.time != time { self.time = time }
    }
}
