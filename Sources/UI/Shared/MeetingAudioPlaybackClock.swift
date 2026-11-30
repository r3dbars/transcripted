import Foundation

/// The Meetings player's playhead alone, published apart from
/// `MeetingAudioPlayback`. Every play button on the page observes the player;
/// only the views that follow the playhead (the open card's transcript and
/// rail, a failed row's scrubber) watch this, so a tick wakes just them.
@MainActor
final class MeetingAudioPlaybackClock: ObservableObject {
    @Published private(set) var time: TimeInterval = 0

    func publish(_ time: TimeInterval) {
        if self.time != time { self.time = time }
    }
}
