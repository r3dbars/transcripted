import AppKit
import SwiftUI

// Meeting-audio controls for the Meetings page: the small round play button
// on every row that kept audio, and the opened card's thin scrubber with
// elapsed and total time (plus the Mix / You / Others picker when the
// meeting kept split tracks). Playback runs through
// `MeetingAudioPlayback.shared`, and transcript lines still play from their
// time. Unified transcript rows follow playback and pause auto-follow on scroll.

/// The round play/pause: drawn at 22 pt, hit at 40 pt. A closed row draws a
/// quiet outline; the opened card draws it filled. Playing is filled ink
/// with a pause glyph either way.
struct HomeMeetingPlayButton: View {
    enum Look {
        /// A closed row: hairline ring, grey triangle.
        case outline
        /// The opened card: filled ink.
        case filled
    }

    let audio: MeetingAudioAttachment
    var look: Look = .outline
    var automationIdentifier = "transcripted.home.meeting.play"

    @ObservedObject private var playback = MeetingAudioPlayback.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    nonisolated static let size: CGFloat = 22
    private var size: CGFloat { Self.size }

    private var hitTargetSize: CGFloat {
        HomeHitTarget.hitSize(forVisibleSize: size)
    }

    private var selectedChoice: MeetingAudioPlaybackChoice? {
        playback.activeChoice(for: audio) ?? playback.preferredChoice(for: audio)
    }

    private var isPlaying: Bool {
        playback.isActive(audio) && playback.isPlaying
    }

    private var isUnavailable: Bool {
        playback.isUnavailable(audio, choice: selectedChoice)
    }

    private var isFilled: Bool {
        !isUnavailable && (isPlaying || look == .filled)
    }

    private var help: String {
        if isUnavailable { return "This meeting's audio couldn't be played" }
        return isPlaying ? "Pause" : "Play meeting"
    }

    var body: some View {
        Button {
            playback.toggle(audio, choice: selectedChoice)
        } label: {
            ZStack {
                Circle()
                    .fill(isFilled ? LibraryTokens.ink : Color.clear)
                Circle()
                    .strokeBorder(
                        isFilled ? Color.clear : (isHovering ? LibraryTokens.ink2 : DesignTokens.hairlineStrong),
                        lineWidth: 1
                    )
                Image(systemName: isUnavailable ? "exclamationmark" : (isPlaying ? "pause.fill" : "play.fill"))
                    .playDiscGlyph(showingPlay: !isPlaying && !isUnavailable)
                    .foregroundStyle(glyphColor)
            }
            .frame(width: Self.size, height: Self.size)
            .frame(width: hitTargetSize, height: hitTargetSize)
            .contentShape(Circle())
        }
        .buttonStyle(PressScaleButtonStyle())
        // The 40 pt hit shape overhangs the row instead of growing it.
        .padding(-(hitTargetSize - Self.size) / 2)
        .onHover { isHovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isPlaying)
        .help(help)
        .accessibilityLabel(Text(help))
        .accessibilityIdentifier(automationIdentifier)
    }

    private var glyphColor: Color {
        if isUnavailable { return LibraryTokens.attention }
        return isFilled ? DesignTokens.paper : LibraryTokens.ink2
    }
}

/// The opened card's scrubber: elapsed · thin bar · total, and the track
/// picker when there is more than one. Before the audio has loaded, the total
/// is the meeting's length and clicking the bar starts playing from there;
/// with no length to go on, the times stay hidden until it plays.
struct HomeMeetingScrubber: View {
    let audio: MeetingAudioAttachment
    /// The meeting's length, used until the audio itself says.
    let fallbackDuration: TimeInterval?

    @ObservedObject private var playback = MeetingAudioPlayback.shared
    /// Updated from `playback.clock` only while this meeting is active so an
    /// open failed row never ticks at 10 Hz while another meeting plays.
    @State private var clockTime: TimeInterval = 0
    /// `@GestureState`, like `HomeMeetingScrubRail`, so a drag the system
    /// cancels (Cmd-Tab, the window losing focus) lets go of the bar instead
    /// of leaving it frozen while the audio plays on.
    @GestureState private var dragFraction: Double?

    private var isActive: Bool { playback.isActive(audio) }

    /// The playing length, else the file's probed length, else the meeting's,
    /// same as the saved meeting's rail, so a click on the bar plays from
    /// there before the audio has ever been opened.
    private var total: TimeInterval {
        playback.knownDuration(for: audio, fallback: fallbackDuration)
    }

    var body: some View {
        let liveFraction = isActive && total > 0 ? min(max(clockTime / total, 0), 1) : 0
        let fraction = dragFraction ?? liveFraction
        // No times until the length is known (a failed meeting before it
        // plays), rather than "0:00 / 0:00".
        let clocks = HomeMeetingCardPresentation.scrubberClockTexts(fraction: fraction, total: total)
        HStack(spacing: 8) {
            if let clocks {
                // Sized by the total, so the bar doesn't shift when the
                // elapsed time gains a digit (9:59 to 10:00, 59:59 to 1:00:00).
                ZStack(alignment: .leading) {
                    Text(clocks.total)
                        .hidden()
                        .accessibilityHidden(true)
                    Text(clocks.elapsed)
                }
                .frame(minWidth: 28, alignment: .leading)
            }
            bar(fraction: fraction)
            if let clocks {
                Text(clocks.total)
            }
            MeetingAudioSourceMenu(
                attachment: audio,
                selectedChoiceID: selectedChoiceBinding
            ) { choice in
                playback.switchSource(audio, choice: choice)
            }
        }
        .font(TextRole.small.font())
        .monospacedDigit()
        .foregroundStyle(LibraryTokens.ink3)
        .lineLimit(1)
        .onAppear {
            if isActive { clockTime = playback.currentPlaybackTime(for: audio) }
        }
        .task(id: audio.id) {
            playback.probeDurationIfNeeded(for: audio)
        }
        .onReceive(playback.clock.$time) { time in
            guard isActive else { return }
            if clockTime != time { clockTime = time }
        }
        .onChange(of: isActive) { _, active in
            clockTime = active ? playback.currentPlaybackTime(for: audio) : 0
        }
    }

    private var selectedChoiceBinding: Binding<String?> {
        Binding(
            get: { (playback.activeChoice(for: audio) ?? playback.preferredChoice(for: audio))?.id },
            set: { playback.setPreferredChoiceID($0, for: audio) }
        )
    }

    private func bar(fraction: Double) -> some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let clamped = CGFloat(min(max(fraction, 0), 1))
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(DesignTokens.hairlineStrong)
                    .frame(height: 2)
                Capsule()
                    .fill(LibraryTokens.ink)
                    .frame(width: width * clamped, height: 2)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($dragFraction) { value, state, _ in
                        state = Double(min(max(value.location.x / width, 0), 1))
                    }
                    .onEnded { value in
                        seek(to: Double(min(max(value.location.x / width, 0), 1)))
                    }
            )
        }
        // A 20 pt target around the 2 pt bar; the extra overhangs the row
        // so the scrubber line keeps its height.
        .frame(height: 20)
        .padding(.vertical, -4)
        .help("Click to play from there")
        .accessibilityElement()
        .accessibilityLabel(Text("Playback position"))
        .accessibilityValue(Text(
            "\(MeetingAudioPlayback.clockText(fraction * total)) of \(MeetingAudioPlayback.clockText(total))"
        ))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: skip(by: 15)
            case .decrement: skip(by: -15)
            @unknown default: break
            }
        }
        .accessibilityIdentifier("transcripted.home.meeting.scrubber")
    }

    private func seek(to fraction: Double) {
        let clamped = min(max(fraction, 0), 1)
        if isActive, total > 0 {
            let wasPaused = playback.isPaused
            let effectiveDuration = total
            playback.seek(audio, progress: clamped)
            if wasPaused, clamped * effectiveDuration < effectiveDuration - 0.05 { playback.resume() }
        } else if total > 0 {
            playback.play(
                audio,
                from: clamped * total,
                fallbackDuration: total,
                rejectsStartPastEnd: false
            )
        } else {
            playback.toggle(audio, fallbackDuration: fallbackDuration)
        }
    }

    private func skip(by seconds: TimeInterval) {
        if isActive {
            playback.skip(audio, by: seconds)
        } else if seconds > 0, total > 0 {
            playback.play(audio, from: min(seconds, total))
        }
    }
}

/// A speaker's color in a meeting transcript: the same voice-print palette
/// (`VoicePrintStyle`) the Speakers page and the island use, so a saved person
/// is one color everywhere. A saved person is keyed by their profile ID, like
/// their print; an unsaved voice by its transcript key. Text takes the darker
/// readable shade on light windows (`SpeakerPrintTextInk`).
enum HomeMeetingSpeakerColor {
    private static let paletteColors: [Color] = (0..<VoicePrintStyle.palette.count).map { index in
        Color(nsColor: makeNSColor(colorIndex: index))
    }

    static func color(for identity: HomeMeetingSpeakerIdentity) -> Color {
        let index = HomeMeetingSpeakerPalette.colorIndex(
            persistentSpeakerID: identity.persistentSpeakerID,
            stableID: identity.stableID
        )
        guard !paletteColors.isEmpty else { return LibraryTokens.ink }
        let slot = ((index % paletteColors.count) + paletteColors.count) % paletteColors.count
        return paletteColors[slot]
    }

    private static func makeNSColor(colorIndex: Int) -> NSColor {
        func make(_ ink: VoicePrintRGBA) -> NSColor {
            NSColor(srgbRed: ink.red, green: ink.green, blue: ink.blue, alpha: ink.alpha)
        }
        return DesignTokens.dynamic(
            dark: make(SpeakerPrintTextInk.hint(colorIndex: colorIndex, dark: true)),
            light: make(SpeakerPrintTextInk.hint(colorIndex: colorIndex, dark: false))
        )
    }
}
