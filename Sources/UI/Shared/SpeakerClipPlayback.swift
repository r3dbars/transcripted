import AppKit
import AVFoundation
import CryptoKit
import Foundation

/// Plays one persisted speaker sample clip at a time.
///
/// SwiftUI rows observe the `@Published` state; `stateDidChangeNotification`
/// serves `NotchIslandVoiceRowView`.
@MainActor
final class SpeakerClipPlayback: ObservableObject {
    static let shared = SpeakerClipPlayback()
    static let stateDidChangeNotification = Notification.Name("SpeakerClipPlaybackStateDidChange")

    /// The clip currently playing, if any. Deliberately the source of truth
    /// for "is this clip playing": it flips on our own play/stop/finish
    /// transitions rather than consulting `NSSound.isPlaying` at read time,
    /// so observers and the AX layer always agree with what was started.
    @Published private(set) var activeURL: URL?
    /// Quote validated against the same wav bytes that started playing.
    /// Nil when the sidecar does not describe those bytes, or nothing is playing.
    @Published private(set) var activeValidatedQuote: String?
    @Published private(set) var activeRetainedSample: SpeakerRetainedAudioSample?

    private final class PlaybackDelegate: NSObject, NSSoundDelegate {
        func sound(_ sound: NSSound, didFinishPlaying flag: Bool) {
            Task { @MainActor in
                SpeakerClipPlayback.shared.finishIfActive(sound)
            }
        }
    }

    private let playbackDelegate = PlaybackDelegate()
    private var activeSound: NSSound?
    private var pendingLoadURL: URL?
    private let retainedAudioPlayer = AVPlayerRetainedAudioPlayer()
    /// Bumped on every retained-range start and stop. Player callbacks carry
    /// the value they were made under and are dropped once it moves on, so a
    /// superseded seek or a late end never stops or restarts the current sample.
    private var retainedPlaybackGeneration = 0

    // MARK: - Static facade (AppKit consumers, existing call sites)

    static func play(_ url: URL) { shared.play(url) }
    static func isPlaying(_ url: URL) -> Bool { shared.isPlaying(url) }
    static func stop() { shared.stop() }

    // MARK: - Instance API

    func play(_ url: URL) {
        if activeURL == url || pendingLoadURL == url {
            stop()
            return
        }

        stop()

        // Load WAV bytes, SHA-256 sidecar verification, and NSSound off the
        // main thread so VoicePrint playback clicks never hitch UI animation.
        // Keep activeURL nil until sound.play() succeeds so the displayed quote
        // never flickers to nil while the clip is still loading.
        retainedPlaybackGeneration += 1
        let generation = retainedPlaybackGeneration
        pendingLoadURL = url
        Task.detached(priority: .userInitiated) { [weak self] in
            let wavData = try? Data(contentsOf: url)
            guard let wavData, !wavData.isEmpty else {
                await MainActor.run { [weak self] in
                    guard let self, self.retainedPlaybackGeneration == generation else { return }
                    self.pendingLoadURL = nil
                }
                return
            }
            let digest = SpeakerClipSidecarQuote.sha256Hex(wavData)
            let quote = SpeakerClipSidecarQuote.validatedText(nextTo: url, byteCount: wavData.count, digest: digest)
            let sound = NSSound(data: wavData)
            await MainActor.run { [weak self] in
                guard let self, self.retainedPlaybackGeneration == generation, self.pendingLoadURL == url else { return }
                self.pendingLoadURL = nil
                guard let sound else { return }
                sound.delegate = self.playbackDelegate
                // Pause (never stop or resume) meeting audio so the sample
                // isn't heard on top of the meeting.
                MeetingAudioPlayback.shared.pause()
                if sound.play() {
                    self.activeURL = url
                    self.activeValidatedQuote = quote
                    self.activeSound = sound
                    self.notifyStateDidChange()
                } else {
                    // Nothing is playing, so don't keep the clip's bytes.
                    sound.delegate = nil
                }
            }
        }
    }

    func isPlaying(_ url: URL) -> Bool {
        activeURL == url
    }

    /// Stream a short range from retained audio instead of loading a long
    /// meeting into NSSound or saving an unconfirmed global profile sample.
    func play(_ sample: SpeakerRetainedAudioSample) {
        if activeRetainedSample == sample {
            stop()
            return
        }
        stop()
        guard sample.startTime.isFinite, sample.startTime >= 0,
              sample.duration.isFinite, sample.duration > 0, sample.duration <= 8,
              let url = OwnFileResolver.resolveExistingFile(candidateURLs: [sample.url]) else { return }

        retainedPlaybackGeneration += 1
        let generation = retainedPlaybackGeneration
        activeRetainedSample = sample
        retainedAudioPlayer.load(url, endTime: sample.startTime + sample.duration) { [weak self] in
            guard let self, self.retainedPlaybackGeneration == generation else { return }
            self.stop()
        }
        retainedAudioPlayer.seek(to: sample.startTime) { [weak self] finished in
            guard let self, self.retainedPlaybackGeneration == generation else { return }
            guard finished else {
                self.stop()
                return
            }
            MeetingAudioPlayback.shared.pause()
            self.retainedAudioPlayer.play()
            self.notifyStateDidChange()
        }
    }

    func isPlaying(_ sample: SpeakerRetainedAudioSample) -> Bool {
        activeRetainedSample == sample
    }

    func stop() {
        pendingLoadURL = nil
        activeSound?.delegate = nil
        activeSound?.stop()
        activeSound = nil
        activeURL = nil
        activeValidatedQuote = nil
        retainedPlaybackGeneration += 1
        retainedAudioPlayer.unload()
        activeRetainedSample = nil
        notifyStateDidChange()
    }

    private func finishIfActive(_ sound: NSSound) {
        guard activeSound === sound else { return }
        activeSound?.delegate = nil
        activeSound = nil
        activeURL = nil
        activeValidatedQuote = nil
        notifyStateDidChange()
    }

    private func notifyStateDidChange() {
        NotificationCenter.default.post(
            name: Self.stateDidChangeNotification,
            object: activeURL
        )
    }
}

/// Streams one range of a retained recording for `SpeakerClipPlayback`.
/// Callbacks arrive on the main actor and may be late: they can fire after a
/// newer `load` or after `unload`, and the caller drops them.
///
/// The `AVPlayer` is made on the first `load` and let go on `unload`, so the
/// shared clip player (which the main window's close stops) never stands up
/// AVFoundation playback for someone who never plays a retained sample.
@MainActor
final class AVPlayerRetainedAudioPlayer {
    private var player: AVPlayer?
    private var observers: [NSObjectProtocol] = []
    private var statusObserver: NSKeyValueObservation?

    nonisolated init() {}

    private func playerForLoad() -> AVPlayer {
        if let player { return player }
        let player = AVPlayer()
        self.player = player
        return player
    }

    func load(_ url: URL, endTime: Double, onEnd: @escaping @MainActor @Sendable () -> Void) {
        removeObservers()
        let player = playerForLoad()
        let item = AVPlayerItem(url: url)
        item.forwardPlaybackEndTime = CMTime(seconds: endTime, preferredTimescale: 600)
        player.replaceCurrentItem(with: item)
        statusObserver = item.observe(\.status, options: [.initial, .new]) { item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor in onEnd() }
        }
        for name in [Notification.Name.AVPlayerItemDidPlayToEndTime, .AVPlayerItemFailedToPlayToEndTime] {
            observers.append(NotificationCenter.default.addObserver(
                forName: name,
                object: item,
                queue: .main
            ) { _ in
                Task { @MainActor in onEnd() }
            })
        }
    }

    func seek(to time: Double, completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        guard let player else {
            Task { @MainActor in completion(false) }
            return
        }
        player.seek(
            to: CMTime(seconds: time, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        ) { finished in
            Task { @MainActor in completion(finished) }
        }
    }

    func play() {
        player?.play()
    }

    func unload() {
        removeObservers()
        guard let player else { return }
        player.pause()
        player.replaceCurrentItem(with: nil)
        self.player = nil
    }

    private func removeObservers() {
        statusObserver?.invalidate()
        statusObserver = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }
}

/// Decodes the sidecar JSON by key so this module does not name the Core
/// sidecar type. The quote is returned only when it describes `wavData`.
enum SpeakerClipSidecarQuote {
    struct Payload: Decodable {
        var sampleText: String
        var formatVersion: Int
        var wavByteCount: Int
        var wavSHA256: String
    }

    static func validatedText(nextTo clipURL: URL, wavData: Data) -> String? {
        validatedText(nextTo: clipURL, byteCount: wavData.count, digest: sha256Hex(wavData))
    }

    static func validatedText(nextTo clipURL: URL, byteCount: Int, digest: @autoclosure () -> String) -> String? {
        let url = clipURL.deletingPathExtension().appendingPathExtension("json")
        guard let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.formatVersion == 1,
              payload.wavByteCount > 0,
              !payload.wavSHA256.isEmpty,
              byteCount == payload.wavByteCount,
              digest() == payload.wavSHA256.lowercased() else {
            return nil
        }
        let text = payload.sampleText.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        for byte in digest {
            bytes.append(hexDigits[Int(byte >> 4)])
            bytes.append(hexDigits[Int(byte & 0x0f)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
