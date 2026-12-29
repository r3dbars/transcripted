import Combine
import Foundation
@preconcurrency import AVFoundation
import TranscriptedCore

/// Routes the meeting recorder's live PCM to the island's live transcript
/// while a meeting records. The final meeting pipeline still independently
/// diarizes, transcribes and saves its authoritative Markdown.
@MainActor
final class LiveMeetingTranscriptService {
    static let shared = LiveMeetingTranscriptService()
    private(set) var sessionID: UUID?
    private var state = "idle"
    /// A meeting is recording; a dictation inside it shows the meeting's
    /// transcript on hover, not its own preview.
    var isRecording: Bool { state == "recording" }
    private var deliveryEnabled: ((Bool, UInt64) -> Void)?
    private var previewEpoch: UInt64 = 0
    private var captionsYield: (@MainActor @Sendable () -> Bool)?
    private var captionsCaptureSystemAudio = true
    /// `captionsYield`'s answer, kept current on main for the caption tracks'
    /// drain loops so they never hop to the main actor to ask.
    nonisolated private let captionsYieldFlag = LiveMeetingCaptionYield()
    private var captionsYieldWatch: AnyCancellable?
    private var lastDelivery: (enabled: Bool, epoch: UInt64)?
    private var captionsStatusWatch: AnyCancellable?
    private var captionsSetting = NotchIslandPreferences.showsLiveTranscript()
    private var sharingID = NotchIslandPreferences.liveTranscriptSharingID()
    private let publisher: LiveMeetingAgentPublisher? = AutomatedLaunchEnvironment.isActive()
        ? nil : LiveMeetingAgentPublisher(root: { FileManager.default.transcriptedAppSupportRootURL })
    private var settingsObserver: NSObjectProtocol?

    private init() {
        LiveMeetingCaptions.shared.onCaption = { [weak self] id, track, text, committed in
            guard let self, self.sharingID != nil else { return }
            self.publisher?.receive(recording: id, track: track, text: text, committed: committed)
        }
        // Captions that fail to load stop needing audio.
        captionsStatusWatch = LiveMeetingCaptions.shared.$status
            .removeDuplicates()
            // @Published fires before the value lands; read it after.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.updateDelivery() }
            }
        // Turning "Live transcript" on or off mid-meeting applies on the next
        // main-queue turn. Delivered on the posting thread and hopped to main
        // asynchronously on purpose: a `queue: .main` observer makes every
        // background UserDefaults write wait for the main thread, and a writer
        // holding a lock that main is waiting on then hangs the app for good.
        settingsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: UserDefaults.standard, queue: nil
        ) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let setting = NotchIslandPreferences.showsLiveTranscript()
                    guard setting != self.captionsSetting ||
                          self.sharingID != NotchIslandPreferences.liveTranscriptSharingID() else { return }
                    self.captionsSetting = setting
                    self.refreshCaptions()
                    if setting {
                        LiveMeetingCaptions.shared.prewarm()
                    } else {
                        LiveMeetingCaptions.shared.cancelPrewarm()
                    }
                }
            }
        }
        if captionsSetting { LiveMeetingCaptions.shared.prewarm() }
    }

    func beginCapture(sessionID: UUID, router: STTRouter,
                      capturesSystemAudio: Bool,
                      deliveryEnabled: @escaping (Bool, UInt64) -> Void,
                      shouldCaptionsYield: @escaping @MainActor @Sendable () -> Bool = { false }) {
        self.setDelivery(false)
        previewEpoch &+= 1
        self.sessionID = sessionID
        captionsCaptureSystemAudio = capturesSystemAudio
        self.deliveryEnabled = deliveryEnabled
        state = "recording"
        captionsYield = shouldCaptionsYield
        syncCaptionsYield()
        captionsYieldWatch = Publishers.Merge(
            router.$isRecording.removeDuplicates().map { _ in () },
            router.$isTranscribing.removeDuplicates().map { _ in () }
        )
        // @Published fires before the value lands; read it after.
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            MainActor.assumeIsolated { self?.syncCaptionsYield() }
        }
        refreshCaptions()
    }

    /// Starts or stops the island's live transcript to match the setting,
    /// for the recording in progress. Safe to call any time.
    func refreshCaptions() {
        let captions = LiveMeetingCaptions.shared
        let grant = NotchIslandPreferences.liveTranscriptSharingID()
        if sharingID != grant {
            publisher?.revoke()
            sharingID = grant
            // A recognizer may hold seconds of audio queued before opt-in.
            // Start fresh without publishing any prior turns or partials.
            if grant != nil {
                setDelivery(false)
                previewEpoch &+= 1
                captions.stop()
            }
        }
        let wanted = state == "recording" && NotchIslandPreferences.showsLiveTranscript()
        if wanted, let sessionID, captionsYield != nil {
            if let grant {
                publisher?.start(recording: sessionID, consent: grant, capturesSystemAudio: captionsCaptureSystemAudio)
            }
            captions.start(sessionID: sessionID, previewEpoch: previewEpoch,
                           capturesSystemAudio: captionsCaptureSystemAudio,
                           shouldYield: captionsYieldFlag)
        } else if !wanted {
            captions.stop()
        }
        updateDelivery()
    }

    private func syncCaptionsYield() {
        captionsYieldFlag.set(captionsYield?() ?? false)
    }

    /// Core restarts its delivery generation (dropping buffers in flight and
    /// zeroing its drop count) on every call, so only call when something
    /// actually changed.
    private func setDelivery(_ enabled: Bool) {
        guard lastDelivery?.enabled != enabled || lastDelivery?.epoch != previewEpoch else { return }
        lastDelivery = (enabled, previewEpoch)
        deliveryEnabled?(enabled, previewEpoch)
    }

    /// Live PCM flows while the island's live transcript wants it.
    private func updateDelivery() {
        if state == "recording", LiveMeetingCaptions.shared.status == .unavailable, let sessionID {
            publisher?.resolve(recording: sessionID, savedMeeting: nil)
        }
        setDelivery(state == "recording" && LiveMeetingCaptions.shared.isActive)
    }

    func finishCapture(sessionID: UUID, awaitingSave: Bool) {
        guard self.sessionID == sessionID else { return }
        setDelivery(false)
        LiveMeetingCaptions.shared.stop(sessionID: sessionID)
        if awaitingSave {
            publisher?.stop(recording: sessionID)
        } else {
            publisher?.resolve(recording: sessionID, savedMeeting: nil)
        }
        captionsYieldWatch = nil
        captionsYield = nil
        state = "finished"
    }

    func resolve(sessionID: UUID, savedMeeting: StyledMeetingTranscript?) {
        publisher?.resolve(recording: sessionID, savedMeeting: savedMeeting)
    }

    /// Invoked on Core's bounded live-delivery worker, not an audio callback.
    nonisolated func receive(_ buffer: AVAudioPCMBuffer, source: LiveMeetingAudioSource, capturedAt: TimeInterval, previewEpoch: UInt64) {
        guard let samples = LiveMeetingAudioDownmix.monoSamples(buffer), !samples.isEmpty else { return }
        let rate = buffer.format.sampleRate
        guard rate.isFinite, rate >= 8_000, rate <= 192_000 else { return }
        let resampled = AudioResampler.resample(samples, from: rate, to: 16_000)
        LiveMeetingCaptions.inlet.offer(resampled, track: source == .microphone ? .microphone : .system,
                                        previewEpoch: previewEpoch)
    }
}
