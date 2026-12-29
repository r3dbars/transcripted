import Foundation

/// Whether the notch island shows up in screen sharing, screen recordings
/// and screenshots. Off by default, like every other overlay, so a shared
/// screen never shows live dictation; people who want to demo or capture it
/// turn it on.
enum NotchIslandPreferences {
    static let visibleInScreenSharingKey = "notchIslandVisibleInScreenSharing"

    static func visibleInScreenSharing(userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.bool(forKey: visibleInScreenSharingKey)
    }

    static func setVisibleInScreenSharing(_ visible: Bool, userDefaults: UserDefaults = .standard) {
        userDefaults.set(visible, forKey: visibleInScreenSharingKey)
    }

    static let meetingMicMuteControlKey = "notchIslandMeetingMicMuteControl"

    static func meetingMicMuteControlEnabled(userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.bool(forKey: meetingMicMuteControlKey)
    }

    /// Recheck at dispatch so a previously rendered Mute button cannot bypass Settings.
    static func allowsMeetingMicChange(toMuted: Bool, userDefaults: UserDefaults = .standard) -> Bool {
        !toMuted || meetingMicMuteControlEnabled(userDefaults: userDefaults)
    }

    /// Local display keeps the original preference. Sharing needs a separate opt-in.
    static let showsLiveTranscriptKey = LiveTranscriptAccess.captionsKey
    static let sharesLiveTranscriptKey = LiveTranscriptAccess.sharingKey

    static func showsLiveTranscript(userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.bool(forKey: showsLiveTranscriptKey)
    }

    static func setShowsLiveTranscript(_ shows: Bool, userDefaults: UserDefaults = .standard) {
        if !shows || !showsLiveTranscript(userDefaults: userDefaults) {
            setSharesLiveTranscript(false, userDefaults: userDefaults)
        }
        userDefaults.setIfChanged(shows, forKey: showsLiveTranscriptKey)
    }

    /// Each opt-in has its own ID so even a quick off-on can't restore access
    /// to a previous transcript while the old files are being cleaned up.
    static func liveTranscriptSharingID(userDefaults: UserDefaults = .standard) -> UUID? {
        guard showsLiveTranscript(userDefaults: userDefaults),
              let value = userDefaults.string(forKey: sharesLiveTranscriptKey) else { return nil }
        return UUID(uuidString: value)
    }

    static func sharesLiveTranscript(userDefaults: UserDefaults = .standard) -> Bool {
        liveTranscriptSharingID(userDefaults: userDefaults) != nil
    }

    static func setSharesLiveTranscript(_ shares: Bool, userDefaults: UserDefaults = .standard) {
        guard shares, showsLiveTranscript(userDefaults: userDefaults) else {
            userDefaults.removeObjectIfPresent(forKey: sharesLiveTranscriptKey)
            return
        }
        guard !sharesLiveTranscript(userDefaults: userDefaults) else { return }
        userDefaults.set(UUID().uuidString, forKey: sharesLiveTranscriptKey)
    }
}
