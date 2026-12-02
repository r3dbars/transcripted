import AppKit
import AVFoundation
import Combine
import Foundation
import SwiftUI

/// Plays a meeting's kept audio on the Meetings page: play, pause, resume,
/// seek, skip, a transcript line's time, and a real playback speed (1×,
/// 1.25×, 1.5×, 2×). Built on `AVAudioPlayer` with `enableRate`, so a faster
/// speed keeps the pitch. A choice with more than one file (older meetings
/// that kept Mic and System but no Mix) plays them together, started on one
/// shared device time so they stay in step.
///
/// Files open off the main actor (an evicted or slow file must never freeze
/// the window); the request that was asked for last wins. Output only: no
/// audio engine, no input node, so a Bluetooth headset as the default input
/// is never touched here.
@MainActor
final class MeetingAudioPlayback: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let shared = MeetingAudioPlayback()

    /// The speeds the player offers, in the order its speed button steps.
    nonisolated static let playbackRates: [Float] = [1, 1.25, 1.5, 2]

    @Published private(set) var activeAttachmentID: String? {
        didSet {
            if activeAttachmentID != oldValue { activePlayStateChanged.send() }
        }
    }
    @Published private(set) var isPlaying = false {
        didSet {
            if isPlaying != oldValue { activePlayStateChanged.send() }
        }
    }
    @Published private(set) var isPaused = false
    @Published private(set) var isLoading = false
    @Published private(set) var unavailablePlaybackID: String?
    /// Narrow signal for closed card play buttons: fires only when which
    /// meeting is active or whether audio is playing changes, never on
    /// duration probes, speed changes, or source picks.
    let activePlayStateChanged = PassthroughSubject<Void, Never>()
    /// Not `@Published`: it ticks ten times a second and every play button
    /// observes this object. Views that follow the playhead watch `clock`.
    private(set) var currentTime: TimeInterval = 0
    let clock = MeetingAudioPlaybackClock()

    private func setCurrentTime(_ newTime: TimeInterval, explicitJump: Bool = false) {
        currentTime = newTime
        clock.publish(newTime, isExplicitJump: explicitJump)
    }
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var activeChoiceID: String?
    /// The speed every meeting plays at, kept across meetings while the app runs.
    @Published private(set) var playbackRate: Float = 1
    /// Real file durations probed off the main actor for meetings whose
    /// frontmatter didn't record an end time.
    @Published private(set) var probedDurations: [String: TimeInterval] = [:]
    /// Source stem ("microphone", "system_audio", ...) picked in the player,
    /// so a transcript timestamp click starts the same source the menu shows.
    /// Keyed by the meeting's `meetingKey`, so a pick survives the Home rescan
    /// after WAV→M4A recompression without colliding across failed meetings.
    @Published private var pickedSourceStems: [String: String] = [:]
    /// The playing meeting's `meetingKey`: recompression after save gives the
    /// card a new `id` for the same meeting; it must stay the active one.
    private var activeMeetingKey: String?

    private var players: [AVAudioPlayer] = []
    private var progressTimer: Timer?
    /// Bumped by every new start and by stop, so a file that finishes
    /// opening after the person asked for something else is dropped.
    private var loadGeneration = 0
    private var openingTask: Task<(index: Int, box: LoadedPlayers)?, Never>?
    /// The meeting whose files are opening right now, if any.
    private var loadingAttachmentID: String?
    private var loadingMeetingKey: String?
    /// Latest requested playhead and pause state while an async file open is in
    /// flight, so scrubbing or pausing mid-load never snaps back.
    private var pendingStartTime: TimeInterval = 0
    private var pendingStartPaused = false
    /// Avoids reading stale or pre-roll AVAudioPlayer.currentTime during the
    /// 30ms multi-track synchronized start window right after a seek.
    private var seekSettleDeadline: TimeInterval = 0
    private var probingAttachmentIDs: Set<String> = []

    func toggle(
        _ attachment: MeetingAudioAttachment,
        choice: MeetingAudioPlaybackChoice? = nil,
        fallbackDuration: TimeInterval? = nil
    ) {
        let choiceID = (choice ?? preferredChoice(for: attachment))?.id
        let matchesChoice = choice == nil
            || activeChoiceID == nil
            || attachment.playbackChoices.count <= 1
            || Self.sameSource(activeChoiceID, choiceID)
            || Self.sameSource(activeChoice(for: attachment)?.id, choiceID)
        if matchesActive(attachment) && matchesChoice {
            if isPlaying {
                pause()
            } else if isPaused {
                resume()
            } else {
                play(attachment, choice: choice ?? preferredChoice(for: attachment), fallbackDuration: fallbackDuration)
            }
            return
        }

        play(attachment, choice: choice ?? preferredChoice(for: attachment), fallbackDuration: fallbackDuration)
    }

    func play(
        _ attachment: MeetingAudioAttachment,
        choice: MeetingAudioPlaybackChoice? = nil,
        fallbackDuration: TimeInterval? = nil
    ) {
        play(
            attachment,
            choice: choice,
            startTime: 0,
            startPaused: false,
            fallbackDuration: fallbackDuration
        )
    }

    func switchSource(_ attachment: MeetingAudioAttachment, choice: MeetingAudioPlaybackChoice) {
        guard isActive(attachment) else {
            play(attachment, choice: choice)
            return
        }

        play(
            attachment,
            choice: choice,
            startTime: currentPlaybackTime(for: attachment),
            startPaused: isPaused,
            fallbackDuration: duration > 0 ? duration : nil
        )
    }

    /// Best known length for a meeting's audio, falling back from active player
    /// duration -> probed file duration -> frontmatter span -> nil.
    func knownDuration(for attachment: MeetingAudioAttachment, fallback: TimeInterval?) -> TimeInterval {
        if isActive(attachment), duration > 0 { return duration }
        if let probed = probedDurations[attachment.id], probed > 0 { return probed }
        if let fallback, fallback > 0 { return fallback }
        return 0
    }

    /// Reads the file's real length once off the main actor so meetings without
    /// a saved end timestamp still show their playhead, clock and hover pill.
    func probeDurationIfNeeded(for attachment: MeetingAudioAttachment) {
        if isActive(attachment), duration > 0 { return }
        if let probed = probedDurations[attachment.id], probed > 0 { return }
        guard probingAttachmentIDs.insert(attachment.id).inserted else { return }
        let choice = preferredChoice(for: attachment) ?? attachment.defaultPlaybackChoice
        let urls = choice?.urls ?? []
        guard !urls.isEmpty else {
            probingAttachmentIDs.remove(attachment.id)
            return
        }
        let attachmentID = attachment.id
        let meetingKey = attachment.meetingKey
        Task { @MainActor [weak self] in
            let measured = await Self.measureDuration(for: urls)
            guard let self else { return }
            self.probingAttachmentIDs.remove(attachmentID)
            if let measured, measured > 0 {
                self.probedDurations[attachmentID] = max(self.probedDurations[attachmentID] ?? 0, measured)
                if (self.activeAttachmentID == attachmentID || self.activeMeetingKey == meetingKey), self.duration <= 0 {
                    self.duration = measured
                }
            }
        }
    }

    private func play(
        _ attachment: MeetingAudioAttachment,
        choice: MeetingAudioPlaybackChoice?,
        startTime: TimeInterval,
        startPaused: Bool,
        rejectsStartPastEnd: Bool = false,
        fallbackDuration: TimeInterval? = nil
    ) {
        let requestedChoice = choice ?? preferredChoice(for: attachment) ?? attachment.defaultPlaybackChoice
        let candidates = MeetingAudioPlaybackLoadingPolicy.choices(for: attachment, preferredChoice: requestedChoice)
        let clampedStart = max(startTime, 0)
        let known = probedDurations[attachment.id] ?? (fallbackDuration.flatMap { $0 > 0 ? $0 : nil } ?? 0)
        if rejectsStartPastEnd, clampedStart > 0, known > 0, clampedStart >= known {
            NSSound.beep()
            return
        }

        loadGeneration &+= 1
        let generation = loadGeneration
        openingTask?.cancel()

        // Keep previous players intact if rejectsStartPastEnd might still fail
        // on a shorter source; otherwise switch state optimistically right away
        // so Play/Pause and the playhead never snap back while files open.
        if !rejectsStartPastEnd {
            stopProgressTimer()
            releasePlayers()
            loadingAttachmentID = attachment.id
            loadingMeetingKey = attachment.meetingKey
            isLoading = true
            unavailablePlaybackID = nil
            activeMeetingKey = attachment.meetingKey
            activeAttachmentID = attachment.id
            activeChoiceID = requestedChoice?.id
            pendingStartTime = clampedStart
            pendingStartPaused = startPaused
            // Never inherit a previous meeting's duration or guess from startTime.
            duration = known
            let initialTime = known > 0 ? min(clampedStart, known) : clampedStart
            isPlaying = !startPaused
            isPaused = startPaused
            setCurrentTime(initialTime, explicitJump: clampedStart > 0)
        } else {
            // If a previous optimistic load had not produced live players yet,
            // clear its state now so cancelling it cannot leave a phantom Pause.
            if players.isEmpty && activeAttachmentID != nil {
                isLoading = false
                clearActivePlaybackState()
            }
            loadingAttachmentID = attachment.id
            loadingMeetingKey = attachment.meetingKey
            pendingStartTime = clampedStart
            pendingStartPaused = startPaused
        }

        Task { @MainActor [weak self] in
            guard self?.loadGeneration == generation else { return }
            let opening = Self.openPlayers(for: candidates.map(\.urls))
            self?.openingTask = opening
            let loaded = await opening.value
            guard let self, generation == self.loadGeneration else { return }
            self.openingTask = nil
            self.loadingAttachmentID = nil
            self.loadingMeetingKey = nil
            self.isLoading = false
            guard let loaded, candidates.indices.contains(loaded.index) else {
                if !rejectsStartPastEnd || (self.players.isEmpty && self.activeAttachmentID != nil) {
                    self.stop()
                }
                self.unavailablePlaybackID = self.playbackID(for: attachment, choice: requestedChoice)
                NSSound.beep()
                return
            }
            self.start(
                loaded.box.players,
                attachment: attachment,
                choice: candidates[loaded.index],
                startTime: self.pendingStartTime,
                startPaused: self.pendingStartPaused,
                rejectsStartPastEnd: rejectsStartPastEnd
            )
        }
    }

    private func start(
        _ loadedPlayers: [AVAudioPlayer],
        attachment: MeetingAudioAttachment,
        choice: MeetingAudioPlaybackChoice,
        startTime: TimeInterval,
        startPaused: Bool,
        rejectsStartPastEnd: Bool
    ) {
        let loadedDuration = loadedPlayers.map(\.duration).max() ?? 0
        if loadedDuration > 0 {
            probedDurations[attachment.id] = max(probedDurations[attachment.id] ?? 0, loadedDuration)
        }
        // A transcript time can sit past the end of a shorter source (Mic vs
        // System). Starting there would finish instantly and reset the player,
        // so leave whatever is playing alone and just beep.
        if rejectsStartPastEnd, startTime > 0, startTime >= loadedDuration {
            if players.isEmpty && activeAttachmentID != nil {
                stop()
            }
            NSSound.beep()
            return
        }

        stopProgressTimer()
        releasePlayers()

        let clampedStart = min(max(startTime, 0), loadedDuration)
        for player in loadedPlayers {
            player.delegate = self
            player.enableRate = true
            player.rate = playbackRate
            player.currentTime = min(clampedStart, max(player.duration, 0))
        }

        unavailablePlaybackID = nil
        activeMeetingKey = attachment.meetingKey
        activeAttachmentID = attachment.id
        activeChoiceID = choice.id
        players = loadedPlayers
        duration = loadedDuration
        isPlaying = !startPaused
        isPaused = startPaused
        setCurrentTime(clampedStart, explicitJump: clampedStart > 0)

        if startPaused {
            stopProgressTimer()
        } else {
            let started = startPlayersTogether()
            isPlaying = started
            isPaused = !started
            if started {
                startProgressTimer()
            }
        }
    }

    func pause() {
        guard isPlaying else { return }
        if isLoading {
            pendingStartPaused = true
            isPlaying = false
            isPaused = true
            return
        }
        setCurrentTime(livePlayerTime() ?? currentTime)
        for player in players {
            player.pause()
        }
        stopProgressTimer()
        isPlaying = false
        isPaused = true
    }

    func resume() {
        guard isPaused else { return }
        if isLoading {
            pendingStartPaused = false
            isPlaying = true
            isPaused = false
            return
        }
        guard !players.isEmpty else { return }
        // If the playhead is parked at the very end, restart from 0:00 so Play
        // always works instead of stalling silently.
        if duration > 0, currentTime >= duration - 0.05 {
            for player in players {
                player.currentTime = 0
            }
            setCurrentTime(0, explicitJump: true)
        }
        let resumed = startPlayersTogether()
        isPlaying = resumed
        isPaused = !resumed
        if resumed {
            startProgressTimer()
        }
    }

    func stop() {
        loadGeneration &+= 1
        openingTask?.cancel()
        openingTask = nil
        loadingAttachmentID = nil
        loadingMeetingKey = nil
        isLoading = false
        pendingStartTime = 0
        pendingStartPaused = false
        unavailablePlaybackID = nil
        clearActivePlaybackState()
    }

    /// Resets live players and transport state without cancelling an in-flight load.
    private func clearActivePlaybackState() {
        seekSettleDeadline = 0
        stopProgressTimer()
        releasePlayers()
        activeMeetingKey = nil
        activeAttachmentID = nil
        activeChoiceID = nil
        isPlaying = false
        isPaused = false
        setCurrentTime(0)
        duration = 0
    }

    func stopIfActive(attachmentIDs: Set<String>) {
        // Also match the same meeting under its recompressed file names.
        lazy var folders = attachmentIDs.compactMap {
            $0.split(separator: "|").first.map { URL(fileURLWithPath: String($0)).deletingLastPathComponent().path }
        }
        if let loadingAttachmentID,
           attachmentIDs.contains(loadingAttachmentID)
            || (loadingMeetingKey != nil && folders.contains(where: { $0 == loadingMeetingKey })) {
            stop()
            return
        }
        guard let activeAttachmentID else { return }
        guard attachmentIDs.contains(activeAttachmentID) || folders.contains(where: { $0 == activeMeetingKey }) else { return }
        stop()
    }

    func isActive(_ attachment: MeetingAudioAttachment) -> Bool {
        matchesActive(attachment)
    }

    private func matchesActive(_ attachment: MeetingAudioAttachment) -> Bool {
        guard let activeAttachmentID else { return false }
        return activeAttachmentID == attachment.id || activeMeetingKey == attachment.meetingKey
    }

    /// Choice ids carry file paths, which recompression changes; the source
    /// ("microphone", "system_audio", the mix) is what stays the same.
    private static func sameSource(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return lhs == rhs }
        return lhs == rhs || MeetingAudioPlaybackLoadingPolicy.sourceStem(ofChoiceID: lhs) == MeetingAudioPlaybackLoadingPolicy.sourceStem(ofChoiceID: rhs)
    }

    func isActive(_ attachment: MeetingAudioAttachment, choice: MeetingAudioPlaybackChoice?) -> Bool {
        guard matchesActive(attachment) else { return false }
        guard let choice else { return true }
        return Self.sameSource(activeChoiceID, choice.id)
    }

    /// The source the player menu shows for an idle meeting.
    func preferredChoice(for attachment: MeetingAudioAttachment) -> MeetingAudioPlaybackChoice? {
        pickedChoice(for: attachment) ?? attachment.defaultPlaybackChoice
    }

    func setPreferredChoiceID(_ choiceID: String?, for attachment: MeetingAudioAttachment) {
        pickedSourceStems[Self.pickKey(for: attachment)] = choiceID.map(MeetingAudioPlaybackLoadingPolicy.sourceStem(ofChoiceID:))
    }

    private func pickedChoice(for attachment: MeetingAudioAttachment) -> MeetingAudioPlaybackChoice? {
        guard let stem = pickedSourceStems[Self.pickKey(for: attachment)] else { return nil }
        return MeetingAudioPlaybackLoadingPolicy.choice(in: attachment, sourceStem: stem)
    }

    private static func pickKey(for attachment: MeetingAudioAttachment) -> String {
        attachment.meetingKey
    }

    func activeChoice(for attachment: MeetingAudioAttachment) -> MeetingAudioPlaybackChoice? {
        guard matchesActive(attachment) else { return nil }
        if let activeChoiceID, !attachment.playbackChoices.contains(where: { $0.id == activeChoiceID }) {
            let stem = MeetingAudioPlaybackLoadingPolicy.sourceStem(ofChoiceID: activeChoiceID)
            return MeetingAudioPlaybackLoadingPolicy.choice(in: attachment, sourceStem: stem) ?? attachment.defaultPlaybackChoice
        }
        return attachment.playbackChoice(id: activeChoiceID)
    }

    func seek(_ attachment: MeetingAudioAttachment, progress: Double) {
        guard isActive(attachment) else { return }
        let effectiveDuration = knownDuration(for: attachment, fallback: duration)
        guard effectiveDuration > 0 else { return }
        let clampedProgress = min(max(progress, 0), 1)
        let targetTime = effectiveDuration * clampedProgress
        if isLoading {
            pendingStartTime = targetTime
            setCurrentTime(targetTime, explicitJump: true)
            return
        }

        // Update the underlying players BEFORE publishing `clock`
        // so synchronous `clock` observers reading `currentPlaybackTime` never
        // observe the pre-seek position.
        let wasPlaying = isPlaying
        for player in players {
            player.pause()
            player.currentTime = min(targetTime, max(player.duration, 0))
        }
        if wasPlaying {
            let started = startPlayersTogether()
            if !started {
                stopProgressTimer()
                isPlaying = false
                isPaused = true
            }
        }
        setCurrentTime(targetTime, explicitJump: true)
    }

    /// Plays the meeting from `time` seconds in. Used by transcript timestamps:
    /// seeks the loaded audio (keeping the chosen source) and resumes if paused,
    /// or starts this meeting's audio there when something else was loaded.
    /// `rowSourceStem` is the clicked row's own track ("microphone" for a Mic
    /// row). It only decides the source when the user hasn't picked one and
    /// the meeting has no Mix yet, so a "You" row plays your mic, not System.
    func play(
        _ attachment: MeetingAudioAttachment,
        from time: TimeInterval,
        rowSourceStem: String? = nil,
        fallbackDuration: TimeInterval? = nil,
        rejectsStartPastEnd: Bool = true
    ) {
        if isActive(attachment), isLoading {
            let clamped = max(time, 0)
            pendingStartTime = clamped
            pendingStartPaused = false
            isPlaying = true
            isPaused = false
            setCurrentTime(clamped, explicitJump: true)
            return
        }

        guard isActive(attachment), duration > 0 else {
            play(
                attachment,
                choice: pickedChoice(for: attachment)
                    ?? MeetingAudioPlaybackLoadingPolicy.rowChoice(in: attachment, rowSourceStem: rowSourceStem),
                startTime: time,
                startPaused: false,
                rejectsStartPastEnd: rejectsStartPastEnd,
                fallbackDuration: fallbackDuration
            )
            return
        }

        if rejectsStartPastEnd, time >= duration {
            NSSound.beep()
            return
        }

        seek(attachment, progress: min(max(time / duration, 0), 1))
        if isPaused {
            resume()
        }
    }

    func skip(_ attachment: MeetingAudioAttachment, by seconds: TimeInterval) {
        guard isActive(attachment) else { return }
        let effectiveDuration = knownDuration(for: attachment, fallback: duration)
        guard effectiveDuration > 0 else { return }
        let now = isLoading ? pendingStartTime : (livePlayerTime() ?? currentTime)
        let targetTime = min(max(now + seconds, 0), effectiveDuration)
        seek(attachment, progress: targetTime / effectiveDuration)
    }

    func progress(for attachment: MeetingAudioAttachment) -> Double {
        guard isActive(attachment), duration > 0 else { return 0 }
        return min(max(currentTime / duration, 0), 1)
    }

    /// The playhead read straight from the players while this meeting plays,
    /// so a view redrawing every frame (`TimelineView(.animation)`) moves
    /// smoothly between the published quarter-second ticks. 0 when another
    /// meeting (or nothing) is loaded.
    func currentPlaybackTime(for attachment: MeetingAudioAttachment) -> TimeInterval {
        guard isActive(attachment) else { return 0 }
        if isLoading || ProcessInfo.processInfo.systemUptime < seekSettleDeadline {
            return currentTime
        }
        guard isPlaying, let live = livePlayerTime() else { return currentTime }
        return live
    }

    // MARK: Speed

    /// Sets the speed for this and every later meeting, 0.5× to 2×.
    func setPlaybackRate(_ rate: Float) {
        let clamped = min(max(rate, 0.5), 2)
        guard clamped != playbackRate else { return }
        playbackRate = clamped
        guard !players.isEmpty else { return }
        if isPlaying, players.count > 1 {
            // Separate tracks drift if each changes speed on its own; line
            // them up on the playhead and start them together again.
            let now = livePlayerTime() ?? currentTime
            for player in players {
                player.pause()
                player.rate = clamped
                player.currentTime = min(now, max(player.duration, 0))
            }
            setCurrentTime(now)
            startPlayersTogether()
        } else {
            players.forEach { $0.rate = clamped }
        }
    }

    /// 1× → 1.25× → 1.5× → 2× → 1×.
    func cyclePlaybackRate() {
        setPlaybackRate(Self.nextPlaybackRate(after: playbackRate))
    }

    nonisolated static func nextPlaybackRate(after rate: Float) -> Float {
        guard let index = playbackRates.firstIndex(where: { abs($0 - rate) < 0.01 }) else { return playbackRates[0] }
        return playbackRates[(index + 1) % playbackRates.count]
    }

    func buttonTitle(for attachment: MeetingAudioAttachment, choice: MeetingAudioPlaybackChoice? = nil) -> String {
        if isUnavailable(attachment, choice: choice) { return "Unavailable" }
        guard isActive(attachment, choice: choice) else { return "Play" }
        if isPlaying { return "Pause" }
        if isPaused { return "Resume" }
        return "Play"
    }

    func symbolName(for attachment: MeetingAudioAttachment, choice: MeetingAudioPlaybackChoice? = nil) -> String {
        if isUnavailable(attachment, choice: choice) { return "exclamationmark.triangle.fill" }
        guard isActive(attachment, choice: choice) else { return "play.fill" }
        if isPlaying { return "pause.fill" }
        return "play.fill"
    }

    func isUnavailable(_ attachment: MeetingAudioAttachment, choice: MeetingAudioPlaybackChoice? = nil) -> Bool {
        unavailablePlaybackID == playbackID(for: attachment, choice: choice ?? attachment.defaultPlaybackChoice)
    }

    // MARK: Players

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finishedID = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            self?.handlePlayerFinished(finishedID: finishedID)
        }
    }

    private func handlePlayerFinished(finishedID: ObjectIdentifier) {
        guard !isLoading, isPlaying else { return }
        guard players.contains(where: { ObjectIdentifier($0) == finishedID }) else { return }
        guard !players.contains(where: { $0.isPlaying }) else { return }
        if loadingAttachmentID != nil {
            // A reject-path timestamp load is in flight: reset the finished track
            // without bumping loadGeneration so the pending click is not dropped.
            clearActivePlaybackState()
            return
        }
        stop()
    }

    /// Starts every track that still has audio at the playhead on one shared
    /// device time, so split tracks stay in step. False when none could.
    @discardableResult
    private func startPlayersTogether() -> Bool {
        let playable = players.filter { $0.currentTime < $0.duration }
        guard let anchor = playable.first else { return false }
        if playable.count == 1 {
            seekSettleDeadline = 0
            return anchor.play()
        }
        let startAt = anchor.deviceCurrentTime + 0.03
        seekSettleDeadline = ProcessInfo.processInfo.systemUptime + 0.06
        var started = false
        for player in playable {
            started = player.play(atTime: startAt) || started
        }
        return started
    }

    private func releasePlayers() {
        for player in players {
            player.stop()
            player.delegate = nil
        }
        players.removeAll()
    }

    /// The furthest track's position, or nil with nothing loaded.
    private func livePlayerTime() -> TimeInterval? {
        guard !players.isEmpty, duration > 0 else { return nil }
        if ProcessInfo.processInfo.systemUptime < seekSettleDeadline {
            return currentTime
        }
        let latest = players.map(\.currentTime).max() ?? 0
        return min(max(latest, 0), duration)
    }

    /// Measures audio file length off the main actor using `AVAudioFile`.
    private nonisolated static func measureDuration(for urls: [URL]) async -> TimeInterval? {
        await Task.detached(priority: .utility) { () -> TimeInterval? in
            var maxDuration: TimeInterval = 0
            for url in urls {
                if let file = MeetingAudioPlaybackLoadingPolicy.openRetainedFile(for: url, using: { try AVAudioFile(forReading: $0) }),
                   file.processingFormat.sampleRate > 0 {
                    let secs = Double(file.length) / file.processingFormat.sampleRate
                    if secs > maxDuration { maxDuration = secs }
                }
            }
            return maxDuration > 0 ? maxDuration : nil
        }.value
    }

    /// Opens the first candidate whose files all open, off the main actor.
    private nonisolated static func openPlayers(
        for candidates: [[URL]]
    ) -> Task<(index: Int, box: LoadedPlayers)?, Never> {
        Task.detached(priority: .userInitiated) { () -> (index: Int, box: LoadedPlayers)? in
            for (index, urls) in candidates.enumerated() where !urls.isEmpty {
                var opened: [AVAudioPlayer] = []
                for url in urls {
                    guard !Task.isCancelled else { return nil }
                    guard let player = MeetingAudioPlaybackLoadingPolicy.openRetainedFile(
                        for: url, using: { try AVAudioPlayer(contentsOf: $0) }
                    ) else { continue }
                    guard !Task.isCancelled else { return nil }
                    player.enableRate = true
                    player.prepareToPlay()
                    opened.append(player)
                }
                if opened.count == urls.count {
                    return (index, LoadedPlayers(players: opened))
                }
            }
            return nil
        }
    }

    private func startProgressTimer() {
        stopProgressTimer()
        // The transcript highlight trails the audio by at most one tick.
        let timer = Timer(timeInterval: Self.progressTickInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { // scheduled on the main run loop below
                self?.updatePlaybackTime()
            }
        }
        progressTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        updatePlaybackTime()
    }

    nonisolated static let progressTickInterval: TimeInterval = 0.1

    private func stopProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    private func updatePlaybackTime() {
        setCurrentTime(livePlayerTime() ?? 0)
    }

    private func playbackID(for attachment: MeetingAudioAttachment, choice: MeetingAudioPlaybackChoice?) -> String {
        "\(attachment.id)#\(choice?.id ?? "default")"
    }

    /// "0:19", "32:10", "1:02:03": the clock the Meetings card bar and its transcript times show.
    nonisolated static func clockText(_ time: TimeInterval) -> String { formatTime(time) }

    private nonisolated static func formatTime(_ time: TimeInterval) -> String {
        let totalSeconds = max(0, Int(time.rounded(.down)))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%d:%02d", minutes, seconds)
    }
}

/// Players opened off the main actor and handed to it once.
private final class LoadedPlayers: @unchecked Sendable {
    let players: [AVAudioPlayer]
    init(players: [AVAudioPlayer]) { self.players = players }
}

enum MeetingAudioPlaybackLoadingPolicy {
    /// Resolve stem-rematched audio files after WAV→M4A recompression or moves.
    static func playableURL(for url: URL) -> URL {
        OwnFileResolver.resolveExistingFile(candidateURLs: [url]) ?? url
    }

    /// Compression can publish the M4A and remove the WAV between resolution and open.
    static func openRetainedFile<T>(for url: URL, using open: (URL) throws -> T) -> T? {
        let playable = playableURL(for: url)
        guard !Task.isCancelled else { return nil }
        if let file = try? open(playable) { return file }
        guard !Task.isCancelled, playable.pathExtension.lowercased() == "wav" else { return nil }
        let promoted = playable.deletingPathExtension().appendingPathExtension("m4a")
        guard !FileManager.default.fileExists(atPath: playable.path),
              (try? promoted.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              !Task.isCancelled else { return nil }
        return try? open(promoted)
    }

    /// Choice ids are "<file stem>:<path>"; the stem names the source.
    static func sourceStem(ofChoiceID id: String) -> String { String(id.prefix { $0 != ":" }) }

    static func choice(in attachment: MeetingAudioAttachment, sourceStem: String) -> MeetingAudioPlaybackChoice? {
        attachment.playbackChoices.first { Self.sourceStem(ofChoiceID: $0.id) == sourceStem }
    }

    /// Source for a transcript-row click with no user pick.
    static func rowChoice(in attachment: MeetingAudioAttachment, rowSourceStem: String?) -> MeetingAudioPlaybackChoice? {
        let fallback = attachment.defaultPlaybackChoice
        guard let rowSourceStem, let fallback,
              !["playback", "recording"].contains(Self.sourceStem(ofChoiceID: fallback.id)) else {
            return fallback
        }
        return choice(in: attachment, sourceStem: rowSourceStem) ?? fallback
    }

    static func choices(for attachment: MeetingAudioAttachment, preferredChoice: MeetingAudioPlaybackChoice?) -> [MeetingAudioPlaybackChoice] {
        let choices = attachment.playbackChoices
        guard let preferredChoice, choices.contains(where: { $0.id == preferredChoice.id }) else {
            return choices.first.map { [$0] } ?? []
        }
        // Source-aware controls should not silently switch from System to Mic.
        return [preferredChoice]
    }
}
