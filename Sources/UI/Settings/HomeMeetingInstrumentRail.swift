import AppKit
import SwiftUI

// The opened Meetings card's player (owner-approved milled rail, 2026-11-27):
// one 38 pt recessed matte well between the summary and the unified scrollable
// transcript below it: -15 s, a 26 pt play disc, +15 s, the precision scrub
// rail, the clickable two-tone clock, a hairline, the speed button and, when
// split tracks were kept, Mix / You / Others.
//
// Interactive buttons (-15 s, Play/Pause, +15 s, Speed, Source) sit OUTSIDE
// TimelineView(.animation) so high-frequency playhead updates never rebuild
// their hit-testing or drop hover/click events. Played color follows the
// active speaker's VoicePrint color (paper ink for You or silence).

// MARK: - Surfaces

enum HomeMeetingCardSurface {
    private static func dyn(_ dark: NSColor, _ light: NSColor) -> Color {
        Color(nsColor: DesignTokens.dynamic(dark: dark, light: light))
    }
    private static func rgb(_ hex: UInt32, _ alpha: CGFloat) -> NSColor {
        DesignTokens.rgb(hex, alpha: alpha)
    }

    static let fill = dyn(rgb(0x2A2A2D, 1), rgb(0xFFFFFF, 1))
    static let liftedFill = dyn(rgb(0x2E2E32, 1), rgb(0xFCFCFB, 1))
    static let wellFill = dyn(rgb(0x202023, 1), rgb(0xF1F1EE, 1))
    static let wellBorder = dyn(rgb(0xFFFFFF, 0.065), rgb(0x1A1A19, 0.075))
    static let playIdleFill = dyn(rgb(0xFFFFFF, 0.10), rgb(0x1A1A19, 0.075))
    static let playIdleHover = dyn(rgb(0xFFFFFF, 0.17), rgb(0x1A1A19, 0.13))
    static let playIdleBorder = dyn(rgb(0xFFFFFF, 0.09), rgb(0x1A1A19, 0.07))
    static let railTrack = dyn(rgb(0xFFFFFF, 0.11), rgb(0x1A1A19, 0.11))
    static let railGhost = dyn(rgb(0xFFFFFF, 0.17), rgb(0x1A1A19, 0.14))
    static let thumb = dyn(rgb(0xFFFFFF, 1), rgb(0x1A1A19, 1))
    static let onAccent = dyn(rgb(0x171719, 1), rgb(0xF7F7F5, 1))
    static let tooltipFill = Color(nsColor: DesignTokens.rgb(0x141416))
    static let shadow = dyn(rgb(0x000000, 0), rgb(0x000000, 0.06))
    static let openShadow = dyn(rgb(0x000000, 0.22), rgb(0x000000, 0.08))
}

enum HomeMeetingRailInk {
    static func accentColorIndex(for line: HomeMeetingTranscriptLine?) -> Int? {
        guard let line, !line.speaker.isEmpty, !SpeakerNameSelectionPolicy.isOwnerLabel(line.speaker) else {
            return nil
        }
        return colorIndex(for: line)
    }

    static func accent(colorIndex: Int?) -> Color {
        guard let colorIndex else { return LibraryTokens.ink }
        return HomeMeetingPersonInk.ring(colorIndex)
    }

    static func accent(for line: HomeMeetingTranscriptLine?) -> Color {
        accent(colorIndex: accentColorIndex(for: line))
    }

    static func text(for line: HomeMeetingTranscriptLine) -> Color {
        guard !line.speaker.isEmpty, !SpeakerNameSelectionPolicy.isOwnerLabel(line.speaker) else {
            return LibraryTokens.ink
        }
        return HomeMeetingSpeakerColor.color(for: line.identity)
    }

    private static func colorIndex(for line: HomeMeetingTranscriptLine) -> Int {
        HomeMeetingSpeakerPalette.colorIndex(
            persistentSpeakerID: line.identity.persistentSpeakerID,
            stableID: line.identity.stableID
        )
    }
}

// MARK: - The recessed milled rail

struct HomeMeetingInstrumentShell: View {
    let audio: MeetingAudioAttachment
    let fallbackDuration: TimeInterval?
    let timed: HomeMeetingTimedLines
    /// Only updates when a scrub drag crosses into a different transcript line,
    /// avoiding 60–120 Hz redraws of the card and transcript.
    @Binding var scrubActiveLineIndex: Int?

    @ObservedObject private var playback = MeetingAudioPlayback.shared
    @State private var showsRemaining = false
    @State private var dragFraction: Double?
    /// The speaker palette slot that colors the disc and border (nil = paper
    /// ink), and whether the playhead is past the start: stored only when
    /// they change so consecutive lines by one speaker don't rebuild buttons.
    @State private var playheadAccentColorIndex: Int?
    @State private var isPastStart = false

    private var isActive: Bool { playback.isActive(audio) }
    private var isPlayingHere: Bool { isActive && playback.isPlaying }

    private var total: TimeInterval {
        let probed = playback.knownDuration(for: audio, fallback: fallbackDuration)
        if probed > 0 { return probed }
        if let last = timed.lastTimestamp, last > 0 { return last + 5 }
        return 0
    }

    private func accentColorIndex(at time: TimeInterval) -> Int? {
        guard let index = timed.activeIndex(at: time), timed.lines.indices.contains(index) else { return nil }
        return HomeMeetingRailInk.accentColorIndex(for: timed.lines[index])
    }

    private var activeAccent: Color {
        let colorIndex: Int?
        if let dragFraction, total > 0 {
            colorIndex = accentColorIndex(at: dragFraction * total)
        } else {
            colorIndex = isActive ? playheadAccentColorIndex : accentColorIndex(at: 0)
        }
        return HomeMeetingRailInk.accent(colorIndex: colorIndex)
    }

    private var canSkipBack: Bool {
        isActive && (dragFraction.map { $0 * total > 0.5 } ?? isPastStart)
    }

    private func refreshPlayhead(at time: TimeInterval? = nil) {
        let resolvedTime = isActive ? (time ?? playback.currentPlaybackTime(for: audio)) : 0
        let colorIndex = accentColorIndex(at: resolvedTime)
        if colorIndex != playheadAccentColorIndex { playheadAccentColorIndex = colorIndex }
        let pastStart = resolvedTime > 0.5
        if pastStart != isPastStart { isPastStart = pastStart }
    }

    private var canSkipForward: Bool {
        total > 0
    }

    var body: some View {
        HStack(spacing: 0) {
            HomeRailSkipButton(seconds: -15, isDisabled: !canSkipBack) {
                skip(by: -15)
            }

            HomeRailPlayDisc(
                audio: audio,
                fallbackDuration: total > 0 ? total : fallbackDuration,
                accent: activeAccent,
                isPlaying: isPlayingHere
            )
            .padding(.horizontal, 3)

            HomeRailSkipButton(seconds: 15, isDisabled: !canSkipForward) {
                skip(by: 15)
            }

            HomeMeetingLiveScrubCluster(
                audio: audio,
                total: total,
                isActive: isActive,
                isPlayingHere: isPlayingHere,
                timed: timed,
                showsRemaining: $showsRemaining,
                dragFraction: $dragFraction,
                onDragChanged: { fraction in
                    dragFraction = fraction
                    let nextLine = fraction.flatMap { total > 0 ? timed.scrubPreviewIndex(at: $0 * total) : nil }
                    if scrubActiveLineIndex != nextLine {
                        scrubActiveLineIndex = nextLine
                    }
                },
                onCommit: { fraction in
                    seek(to: fraction)
                    dragFraction = nil
                    if scrubActiveLineIndex != nil {
                        scrubActiveLineIndex = nil
                    }
                },
                onSkip: skip(by:)
            )
            .padding(.leading, 10)

            Rectangle()
                .fill(LibraryTokens.hairline)
                .frame(width: 1, height: 14)
                .padding(.leading, 10)
                .padding(.trailing, 6)

            HomeRailSpeedButton(rate: playback.playbackRate, accent: activeAccent) {
                playback.cyclePlaybackRate()
            }

            MeetingAudioSourceMenu(
                attachment: audio,
                selectedChoiceID: selectedChoiceBinding
            ) { choice in
                playback.switchSource(audio, choice: choice)
            }
        }
        .padding(.leading, 6)
        .padding(.trailing, 7)
        .frame(height: 38)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(HomeMeetingCardSurface.wellFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(isPlayingHere ? activeAccent.opacity(0.32) : HomeMeetingCardSurface.wellBorder, lineWidth: 1)
                .allowsHitTesting(false)
        )
        .animation(.easeOut(duration: 0.22), value: isPlayingHere)
        .onAppear {
            playback.probeDurationIfNeeded(for: audio)
            refreshPlayhead()
        }
        .onReceive(playback.clock.$time) { time in
            guard isActive else { return }
            refreshPlayhead(at: time)
        }
        .onChange(of: isActive) { _, _ in refreshPlayhead() }
        .onChange(of: timed.identity) { _, _ in refreshPlayhead() }
        .task(id: audio.id) {
            playback.probeDurationIfNeeded(for: audio)
        }
        .onDisappear {
            dragFraction = nil
            if scrubActiveLineIndex != nil {
                scrubActiveLineIndex = nil
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.home.meeting.player")
    }

    private var selectedChoiceBinding: Binding<String?> {
        Binding(
            get: { (playback.activeChoice(for: audio) ?? playback.preferredChoice(for: audio))?.id },
            set: { playback.setPreferredChoiceID($0, for: audio) }
        )
    }

    // MARK: Actions

    private func seek(to fraction: Double) {
        let clamped = min(max(fraction, 0), 1)
        if isActive {
            let wasPaused = playback.isPaused
            playback.seek(audio, progress: clamped)
            // Only resume if already paused before seeking (dragging to or
            // within the end-restart margin pauses there instead of restarting at 0:00).
            if wasPaused, total > 0, clamped * total < total - 0.05 { playback.resume() }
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
            playback.play(
                audio,
                from: min(seconds, total),
                fallbackDuration: total,
                rejectsStartPastEnd: false
            )
        }
    }
}

// MARK: - Isolated live scrub + clock cluster

/// Only the scrub rail ticks with `TimelineView(.animation)`, keeping buttons
/// and the whole-second clock immune to high-frequency rebuilds.
private struct HomeMeetingLiveScrubCluster: View {
    let audio: MeetingAudioAttachment
    let total: TimeInterval
    let isActive: Bool
    let isPlayingHere: Bool
    let timed: HomeMeetingTimedLines
    @Binding var showsRemaining: Bool
    @Binding var dragFraction: Double?
    let onDragChanged: (Double?) -> Void
    let onCommit: (Double) -> Void
    let onSkip: (TimeInterval) -> Void

    @ObservedObject private var playback = MeetingAudioPlayback.shared
    /// Updated from `playback.clock` only when this meeting is active and
    /// paused (so paused skips/seeks move the rail without double-ticking
    /// during playback or waking idle cards when another meeting plays).
    @State private var pausedClockTime: TimeInterval = 0

    var body: some View {
        HStack(spacing: 12) {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isPlayingHere || dragFraction != nil)) { _ in
                let time: TimeInterval = {
                    if let dragFraction { return dragFraction * total }
                    if !isActive { return 0 }
                    return isPlayingHere ? playback.currentPlaybackTime(for: audio) : pausedClockTime
                }()
                let activeLine = timed.activeIndex(at: time).map { timed.lines[$0] }
                let accent = HomeMeetingRailInk.accent(for: activeLine)

                HomeMeetingScrubRail(
                    time: time,
                    total: total,
                    accent: accent,
                    isPlaying: isPlayingHere,
                    timed: timed,
                    onDragChanged: onDragChanged,
                    onCommit: onCommit,
                    onSkip: onSkip
                )
            }

            if total > 0 {
                HomeMeetingRailClockButton(
                    audio: audio,
                    total: total,
                    isActive: isActive,
                    isPlayingHere: isPlayingHere,
                    timed: timed,
                    showsRemaining: $showsRemaining,
                    dragFraction: dragFraction
                )
            }
        }
        .onAppear {
            if isActive { pausedClockTime = playback.currentPlaybackTime(for: audio) }
        }
        .onReceive(playback.clock.$time) { time in
            guard isActive, !isPlayingHere else { return }
            if pausedClockTime != time { pausedClockTime = time }
        }
        .onChange(of: isActive) { _, active in
            pausedClockTime = active ? playback.currentPlaybackTime(for: audio) : 0
        }
        .onChange(of: isPlayingHere) { _, playing in
            if isActive, !playing {
                pausedClockTime = playback.currentPlaybackTime(for: audio)
            }
        }
    }
}

/// Whole-second elapsed/remaining clock kept outside the 30 Hz scrub timeline
/// so it re-renders at ~1 Hz (2 Hz at 2×) instead of 30–40 Hz.
private struct HomeMeetingRailClockButton: View {
    let audio: MeetingAudioAttachment
    let total: TimeInterval
    let isActive: Bool
    let isPlayingHere: Bool
    let timed: HomeMeetingTimedLines
    @Binding var showsRemaining: Bool
    let dragFraction: Double?

    @State private var clockSecond: Int = 0
    @State private var clockHovered = false

    private var displayedTime: TimeInterval {
        if let dragFraction { return dragFraction * total }
        return isActive ? TimeInterval(clockSecond) : 0
    }

    private var dragAccent: Color {
        guard let dragFraction,
              let index = timed.activeIndex(at: dragFraction * total),
              timed.lines.indices.contains(index) else {
            return LibraryTokens.ink
        }
        return HomeMeetingRailInk.accent(for: timed.lines[index])
    }

    var body: some View {
        let time = displayedTime
        let texts = HomeMeetingRailPresentation.clockTexts(elapsed: time, total: total, showsRemaining: showsRemaining)
        Button {
            showsRemaining.toggle()
        } label: {
            HStack(spacing: 3) {
                Text(texts.elapsed)
                    .fontWeight(.medium)
                    .foregroundStyle(dragFraction != nil ? dragAccent : (isPlayingHere ? LibraryTokens.ink : LibraryTokens.ink2))
                Text("/")
                    .foregroundStyle(LibraryTokens.ink3.opacity(0.6))
                Text(texts.trailing)
                    .foregroundStyle(LibraryTokens.ink3)
            }
            .font(.system(size: 11.5))
            .monospacedDigit()
            .lineLimit(1)
            .frame(minWidth: 86, alignment: .trailing)
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(clockHovered ? DesignTokens.fillStrong : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { clockHovered = $0 }
        .padding(.horizontal, -5)
        .help(showsRemaining ? "Show the meeting's length" : "Show time left")
        .accessibilityLabel(Text(showsRemaining ? "Time left" : "Elapsed and length"))
        .accessibilityValue(Text("\(texts.elapsed), \(texts.trailing)"))
        .accessibilityIdentifier("transcripted.home.meeting.clock")
        .onAppear {
            syncClockSecond(MeetingAudioPlayback.shared.currentPlaybackTime(for: audio))
        }
        .onReceive(MeetingAudioPlayback.shared.clock.$time) { time in
            guard isActive else { return }
            syncClockSecond(time)
        }
        .onChange(of: isActive) { _, active in
            syncClockSecond(active ? MeetingAudioPlayback.shared.currentPlaybackTime(for: audio) : 0)
        }
    }

    private func syncClockSecond(_ time: TimeInterval) {
        let whole = max(0, Int(time.rounded(.down)))
        if whole != clockSecond { clockSecond = whole }
    }
}

// MARK: - Transport controls (static, outside TimelineView)

private struct HomeRailPlayDisc: View {
    let audio: MeetingAudioAttachment
    let fallbackDuration: TimeInterval?
    let accent: Color
    let isPlaying: Bool

    @ObservedObject private var playback = MeetingAudioPlayback.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    private var selectedChoice: MeetingAudioPlaybackChoice? {
        playback.activeChoice(for: audio) ?? playback.preferredChoice(for: audio)
    }

    private var isUnavailable: Bool { playback.isUnavailable(audio, choice: selectedChoice) }

    private var help: String {
        if isUnavailable { return "This meeting's audio couldn't be played" }
        return isPlaying ? "Pause" : "Play"
    }

    var body: some View {
        Button {
            playback.toggle(audio, choice: selectedChoice, fallbackDuration: fallbackDuration)
        } label: {
            ZStack {
                Circle()
                    .fill(isPlaying ? accent : (isHovering ? HomeMeetingCardSurface.playIdleHover : HomeMeetingCardSurface.playIdleFill))
                Circle()
                    .strokeBorder(isPlaying ? Color.clear : HomeMeetingCardSurface.playIdleBorder, lineWidth: 1)
                Image(systemName: isUnavailable ? "exclamationmark" : (isPlaying ? "pause.fill" : "play.fill"))
                    .playDiscGlyph(showingPlay: !isPlaying && !isUnavailable)
                    .foregroundStyle(isUnavailable ? LibraryTokens.attention : (isPlaying ? HomeMeetingCardSurface.onAccent : LibraryTokens.ink))
            }
            .frame(width: 26, height: 26)
            .contentShape(Circle())
        }
        .buttonStyle(PressScaleButtonStyle())
        .onHover { isHovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: isPlaying)
        .help(help)
        .accessibilityLabel(Text(help))
        .accessibilityIdentifier("transcripted.home.meeting.play")
    }
}

private struct HomeRailSkipButton: View {
    let seconds: Int
    let isDisabled: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: seconds < 0 ? "gobackward.15" : "goforward.15")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(
                    isDisabled
                        ? LibraryTokens.ink3.opacity(0.45)
                        : (isHovering ? LibraryTokens.ink : LibraryTokens.ink2)
                )
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(!isDisabled && isHovering ? DesignTokens.fillStrong : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { isHovering = $0 }
        .help(seconds < 0 ? "Back 15 seconds" : "Forward 15 seconds")
        .accessibilityLabel(Text(seconds < 0 ? "Back 15 seconds" : "Forward 15 seconds"))
        .accessibilityIdentifier(seconds < 0 ? "transcripted.home.meeting.skip-back" : "transcripted.home.meeting.skip-forward")
    }
}

private struct HomeRailSpeedButton: View {
    let rate: Float
    let accent: Color
    let action: () -> Void

    @State private var isHovering = false
    private var isFast: Bool { rate > 1.01 }

    var body: some View {
        Button(action: action) {
            Text(HomeMeetingRailPresentation.speedLabel(rate))
                .font(.system(size: 11, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(isFast ? accent : (isHovering ? LibraryTokens.ink : LibraryTokens.ink2))
                .frame(width: 38, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isFast ? accent.opacity(0.14) : (isHovering ? DesignTokens.fillStrong : Color.clear))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(isFast ? accent.opacity(0.3) : Color.clear, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.16), value: isFast)
        .help("Playback speed")
        .accessibilityLabel(Text("Playback speed"))
        .accessibilityValue(Text(HomeMeetingRailPresentation.speedLabel(rate)))
        .accessibilityIdentifier("transcripted.home.meeting.speed")
    }
}

// MARK: - Shared button style

struct HomeRailHoverFillStyle: ButtonStyle {
    var cornerRadius: CGFloat = 6
    var isEnabled = true

    func makeBody(configuration: Configuration) -> some View {
        HomeRailHoverFillBody(configuration: configuration, cornerRadius: cornerRadius, showsFill: isEnabled)
    }
}

private struct HomeRailHoverFillBody: View {
    let configuration: ButtonStyle.Configuration
    let cornerRadius: CGFloat
    let showsFill: Bool
    @State private var isHovering = false

    var body: some View {
        configuration.label
            .foregroundStyle(isHovering ? LibraryTokens.ink : LibraryTokens.ink2)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(showsFill && isHovering ? DesignTokens.fillStrong : Color.clear)
            )
            .opacity(configuration.isPressed ? 0.8 : 1)
            .onHover { isHovering = $0 }
    }
}
