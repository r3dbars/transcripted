import Foundation

enum LiveMeetingTrack: String, Codable, Sendable, CaseIterable {
    case microphone
    case system
}

/// Bind destinations to the epoch that admitted their audio. A conversion
/// that straddles Stop or an opt-in cannot feed a new recognizer.
struct LiveMeetingCaptionTracks<Track: Sendable>: Sendable {
    let epoch: UInt64
    let microphone: Track
    let system: Track?

    func destination(for source: LiveMeetingTrack, admittedAt previewEpoch: UInt64) -> Track? {
        guard previewEpoch == epoch else { return nil }
        switch source {
        case .microphone: return microphone
        case .system: return system
        }
    }
}
