import SwiftUI
import TranscriptedCore

// Unified expandable, auto-following transcript for an opened Meetings card
// (owner-approved 2026-11-27): sits directly below the milled playback bar as a
// compact scrollable transcript window (up to ~156 pt, sizing naturally to
// shorter content) with an "Expand transcript" button at the bottom that
// smoothly grows the same scrollable view (up to ~420 pt).
//
// While audio plays (or while scrubbing the rail), the active spoken line is
// highlighted with a vertical VoicePrint bar and the scroll view smoothly
// follows along. Manual scrolling pauses auto-follow briefly so the reader can
// freely scroll up and down without getting yanked back; scrubbing, jumping to
// a timestamp, or resuming playback resumes following right away.

struct HomeMeetingTranscriptReveal: View {
    let item: RecentMeetingItem
    /// The read transcript, or nil while it loads (or when the read failed).
    let content: HomeMeetingPreviewContent?
    /// Pre-parsed line start times, cached once per preview on the parent card.
    let timed: HomeMeetingTimedLines
    let isLoading: Bool
    /// False = compact scrollable viewport (up to 156 pt); true = tall expanded viewport (up to 420 pt).
    let isShown: Bool
    let knownPeople: [SpeakerNameChoice]
    let savedSpeakerIDs: Set<UUID>
    /// Monotonic speaker-profile version so `HomeMeetingTranscriptLineRow.==`
    /// invalidates stale autocomplete closures in O(1) when profiles change.
    var knownPeopleVersion: UInt64? = nil
    /// Live active line index while scrubbing the rail above, or nil when not scrubbing.
    var scrubActiveLineIndex: Int? = nil
    let onToggle: () -> Void
    let onAssignSpeakers: ([HomeMeetingSpeakerAssignment], @escaping (Bool) -> Void) -> Void

    /// Play/pause and which meeting is loaded. The playhead itself comes from
    /// `playback.clock`, read in `onReceive`, so a tick re-renders this view
    /// only when the spoken line changes.
    @ObservedObject private var playback = MeetingAudioPlayback.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpandHovered = false
    /// Measured content height, so short transcripts never leave blank space.
    /// Clamped just past the tallest viewport: past that every height lays
    /// out the same, and a lazy stack's estimate shifts as rows realize, so
    /// writing it unclamped re-rendered the transcript every frame.
    @State private var measuredContentHeight: CGFloat = 0
    /// Pauses auto-follow for a few seconds after the reader manually scrolls.
    @State private var manualScrollPauseUntil: Date = .distantPast
    /// True while the reader's fingers/wheel/momentum are actively scrolling so
    /// a continuous >6 s drag never gets yanked mid-gesture.
    @State private var isReaderScrolling = false
    /// Timestamp of the last programmatic scroll so interrupting trackpad
    /// momentum with Play / skip / scrub doesn't immediately re-arm the pause.
    @State private var lastProgrammaticScrollAt: Date = .distantPast
    /// The line at the playhead, updated from the clock only when it changes.
    @State private var playheadLineIndex: Int?
    /// Tracks explicit user jumps (`±15 s`, seek, timestamp) so follow-along
    /// clears any manual-scroll pause and scrolls once (never twice).
    @State private var lastHandledJumpGeneration: UInt64 = 0
    @State private var sameLineJumpNonce: UInt64 = 0
    /// Cancellable settle task for long-list reopen / viewport resize centering
    /// so starting a scrub or scrolling cancels it cleanly.
    @State private var settleScrollTask: Task<Void, Never>?
    /// "Fix spelling…" on the plain-text transcript (no dialogue lines).
    @State private var fallbackHeardWord: HomeMeetingHeardWord?

    private typealias P = HomeMeetingCardPresentation

    private static let compactMaxHeight: CGFloat = 156
    private static let expandedMaxHeight: CGFloat = 420
    private static let manualScrollGraceSeconds: TimeInterval = 6

    private var isAudioActiveHere: Bool {
        guard let audio = item.audio else { return false }
        return playback.isActive(audio)
    }

    private var isPlayingHere: Bool {
        isAudioActiveHere && playback.isPlaying
    }

    private var canAutoFollow: Bool {
        !isReaderScrolling && Date() >= manualScrollPauseUntil
    }

    private func clearManualScrollPause() {
        isReaderScrolling = false
        manualScrollPauseUntil = .distantPast
        lastProgrammaticScrollAt = Date()
    }

    private var activeLineIndex: Int? {
        if let scrubActiveLineIndex { return scrubActiveLineIndex }
        guard isAudioActiveHere else { return nil }
        return playheadLineIndex
    }

    private static let measuredHeightLimit = expandedMaxHeight + 16

    private func noteContentHeight(_ height: CGFloat) {
        guard height > 0 else { return }
        let clamped = min(height, Self.measuredHeightLimit)
        if abs(clamped - measuredContentHeight) > 0.5 { measuredContentHeight = clamped }
    }

    @discardableResult
    private func refreshPlayheadLine(at time: TimeInterval? = nil) -> Int? {
        let index: Int?
        if let audio = item.audio, playback.isActive(audio) {
            let resolvedTime = time ?? playback.currentPlaybackTime(for: audio)
            index = timed.activeIndex(at: resolvedTime)
        } else {
            index = nil
        }
        if index != playheadLineIndex { playheadLineIndex = index }
        return index
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle()
                .fill(LibraryTokens.hairline)
                .frame(height: 1)
                .padding(.top, 12)

            transcriptBody
                .padding(.top, 8)
        }
        .animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.88), value: isShown)
        .onReceive(playback.clock.$time) { time in
            guard isAudioActiveHere else { return }
            let previousLine = playheadLineIndex
            let jumpGen = playback.clock.jumpGeneration
            let wasExplicitJump = jumpGen != lastHandledJumpGeneration
            if wasExplicitJump {
                lastHandledJumpGeneration = jumpGen
                clearManualScrollPause()
            }
            let nextLine = refreshPlayheadLine(at: time)
            // When an explicit jump lands on the same long line while the
            // reader was scrolled away, `.onChange(of: active)` won't fire,
            // so bump a nonce to re-center once.
            if wasExplicitJump, nextLine != nil, nextLine == previousLine {
                sameLineJumpNonce &+= 1
            }
        }
        .onChange(of: isAudioActiveHere) { _, _ in refreshPlayheadLine() }
        .onChange(of: timed.identity) { _, _ in refreshPlayheadLine() }
    }

    @ViewBuilder
    private var transcriptBody: some View {
        if let content {
            if content.transcriptLines.isEmpty {
                let text = content.fallbackText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    let cap = isShown ? Self.expandedMaxHeight : Self.compactMaxHeight
                    let needsExpand = measuredContentHeight > Self.compactMaxHeight + 8
                    ScrollView {
                        HomeMeetingSelectableText(text: text) { selection in
                            fallbackHeardWord = HomeMeetingHeardWord(heard: selection.word)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .popover(item: $fallbackHeardWord, arrowEdge: .bottom) { word in
                            HomeMeetingFixSpellingPopover(word: word, transcriptURL: item.transcriptURL) {
                                fallbackHeardWord = nil
                            }
                        }
                        .padding(.vertical, 4)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            noteContentHeight(height)
                        }
                    }
                    .frame(height: measuredContentHeight > 0 ? min(measuredContentHeight, cap) : nil)
                    .frame(maxHeight: cap)
                    if needsExpand {
                        expandFooter(lineCount: nil)
                    }
                }
            } else {
                let all = content.transcriptLines
                let starts = timed.starts
                // Computed ONCE per render before ForEach (never inside the loop).
                let active = activeLineIndex
                // Scrubbing previews a line without playing it, so no row
                // shows the playing state (or runs its level timeline) then.
                let playsActiveLine = isPlayingHere && scrubActiveLineIndex == nil
                let timeColumnWidth = P.timeColumnWidth(
                    longestClock: (timed.lastTimestamp ?? all.lazy.compactMap(\.startSeconds).max())
                        .map(MeetingAudioPlayback.clockText)
                )
                let cap = isShown ? Self.expandedMaxHeight : Self.compactMaxHeight
                let estimatedHeight = CGFloat(all.count) * 30
                let effectiveContentHeight = measuredContentHeight > 0 ? measuredContentHeight : estimatedHeight
                let needsExpand = effectiveContentHeight > Self.compactMaxHeight + 8
                let viewportHeight = min(effectiveContentHeight, cap)

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(all.indices, id: \.self) { index in
                                let line = all[index]
                                let lineStart = index < starts.count ? starts[index] : line.startSeconds
                                HomeMeetingTranscriptLineRow(
                                    meetingID: item.id,
                                    transcriptURL: item.transcriptURL,
                                    line: line,
                                    index: index,
                                    audio: item.audio,
                                    startSeconds: lineStart,
                                    isActive: index == active,
                                    isPlaying: index == active && playsActiveLine,
                                    timeColumnWidth: timeColumnWidth,
                                    isSavedPerson: line.identity.persistentSpeakerID.map(savedSpeakerIDs.contains) ?? false,
                                    knownPeople: knownPeople,
                                    knownPeopleVersion: knownPeopleVersion,
                                    onPlayRequested: {
                                        clearManualScrollPause()
                                    },
                                    onAssign: { assignment, completion in
                                        onAssignSpeakers([assignment], completion)
                                    }
                                )
                                .equatable()
                                .id(index)
                            }
                        }
                        .padding(.vertical, 4)
                        .padding(.trailing, 4)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            noteContentHeight(height)
                        }
                    }
                    .frame(height: viewportHeight)
                    .onScrollPhaseChange { oldPhase, newPhase in
                        let interacting = newPhase == .interacting || newPhase == .decelerating
                        isReaderScrolling = interacting
                        if interacting {
                            settleScrollTask?.cancel()
                            settleScrollTask = nil
                            manualScrollPauseUntil = Date().addingTimeInterval(Self.manualScrollGraceSeconds)
                        } else if (oldPhase == .interacting || oldPhase == .decelerating),
                                  newPhase == .idle,
                                  Date().timeIntervalSince(lastProgrammaticScrollAt) > 0.25 {
                            manualScrollPauseUntil = Date().addingTimeInterval(Self.manualScrollGraceSeconds)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if needsExpand && !isShown {
                            LinearGradient(
                                colors: [Color.clear, HomeMeetingCardSurface.liftedFill.opacity(0.92)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .frame(height: 24)
                            .allowsHitTesting(false)
                        }
                    }
                    .onChange(of: scrubActiveLineIndex) { _, newScrub in
                        if newScrub != nil {
                            settleScrollTask?.cancel()
                            settleScrollTask = nil
                        }
                    }
                    .onChange(of: sameLineJumpNonce) { _, _ in
                        guard isAudioActiveHere, let current = active else { return }
                        scroll(proxy, to: current, immediate: true)
                    }
                    .onChange(of: active) { oldIndex, newIndex in
                        settleScrollTask?.cancel()
                        settleScrollTask = nil
                        guard let newIndex else { return }
                        if scrubActiveLineIndex != nil {
                            clearManualScrollPause()
                            scroll(proxy, to: newIndex, immediate: true)
                        } else if isAudioActiveHere, canAutoFollow {
                            // Paused counts too: a skip or a VoiceOver step
                            // while paused moves the highlight, so follow it.
                            // A long jump lands at once rather than animating
                            // through rows that aren't laid out yet.
                            let isJump = oldIndex.map { abs($0 - newIndex) > 6 } ?? true
                            scroll(proxy, to: newIndex, immediate: isJump)
                        }
                    }
                    .onChange(of: isPlayingHere) { _, playing in
                        guard playing else { return }
                        settleScrollTask?.cancel()
                        settleScrollTask = nil
                        clearManualScrollPause()
                        guard let current = scrubActiveLineIndex ?? refreshPlayheadLine() else { return }
                        scroll(proxy, to: current, immediate: current > 20)
                    }
                    .onChange(of: isShown) { _, _ in
                        // Expand / Show less keeps the spoken line in view
                        // unless the reader manually scrolled away to read.
                        guard let current = active, isAudioActiveHere, canAutoFollow else { return }
                        scrollAfterLayout(proxy, to: current, settleAfterResize: true)
                    }
                    .onAppear {
                        // A card reopened (or a transcript that just loaded)
                        // while its audio plays starts at the spoken line.
                        lastHandledJumpGeneration = playback.clock.jumpGeneration
                        guard let current = scrubActiveLineIndex ?? refreshPlayheadLine() else { return }
                        scrollAfterLayout(proxy, to: current, settleAfterResize: current > 20)
                    }
                    .onDisappear {
                        settleScrollTask?.cancel()
                        settleScrollTask = nil
                    }
                }

                if needsExpand {
                    expandFooter(lineCount: all.count)
                }
            }
        } else if isLoading {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Loading transcript\u{2026}")
            }
            .font(LibraryTokens.meta)
            .foregroundStyle(LibraryTokens.ink3)
            .padding(.vertical, 10)
        }
    }

    /// After the current layout pass, so the rows (and a resized viewport) exist.
    /// When jumping deep into a long `LazyVStack` or resizing the viewport, a
    /// cancellable settle pass re-centers after estimated row heights resolve.
    private func scrollAfterLayout(_ proxy: ScrollViewProxy, to index: Int, settleAfterResize: Bool = false) {
        settleScrollTask?.cancel()
        settleScrollTask = nil
        lastProgrammaticScrollAt = Date()
        DispatchQueue.main.async {
            guard !isReaderScrolling else { return }
            lastProgrammaticScrollAt = Date()
            proxy.scrollTo(index, anchor: .center)
        }
        guard settleAfterResize else { return }
        let settleDelayNs: UInt64 = reduceMotion ? 60_000_000 : 240_000_000
        settleScrollTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: settleDelayNs)
            guard !Task.isCancelled, isAudioActiveHere, canAutoFollow, playheadLineIndex == index else { return }
            lastProgrammaticScrollAt = Date()
            proxy.scrollTo(index, anchor: .center)
        }
    }

    private func scroll(_ proxy: ScrollViewProxy, to index: Int, immediate: Bool) {
        lastProgrammaticScrollAt = Date()
        if reduceMotion || immediate {
            proxy.scrollTo(index, anchor: .center)
        } else {
            withAnimation(.easeOut(duration: 0.18)) {
                proxy.scrollTo(index, anchor: .center)
            }
        }
    }

    private func expandFooter(lineCount: Int?) -> some View {
        let countText = P.lineCountText(lineCount)
        return Button(action: onToggle) {
            HStack(spacing: 6) {
                Image(systemName: isShown ? "chevron.up" : "chevron.down")
                    .font(DesignTokens.IconSize.chevron.font(weight: .semibold))
                Text(isShown ? "Show less" : "Expand transcript")
                    .fontWeight(.medium)
                if let countText {
                    Text("\u{00B7}")
                        .foregroundStyle(LibraryTokens.ink3)
                    Text(countText)
                        .monospacedDigit()
                        .foregroundStyle(LibraryTokens.ink3)
                }
            }
            .font(LibraryTokens.meta)
            .foregroundStyle(isExpandHovered ? LibraryTokens.ink : LibraryTokens.ink2)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isExpandHovered ? DesignTokens.fill : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isExpandHovered = $0 }
        .padding(.top, 4)
        // The visible words, so Voice Control's "Click Show less" works.
        .accessibilityLabel(Text(isShown ? "Show less" : "Expand transcript"))
        .accessibilityIdentifier("transcripted.home.meeting.show-more")
    }
}

// MARK: - Transcript line

struct HomeMeetingTranscriptLineRow: View, Equatable {
    let meetingID: String
    let transcriptURL: URL
    let line: HomeMeetingTranscriptLine
    let index: Int
    let audio: MeetingAudioAttachment?
    let startSeconds: TimeInterval?
    let isActive: Bool
    /// True only on the active row while audio plays, so a play/pause flip
    /// re-renders that one row, never the rest of the list.
    let isPlaying: Bool
    /// One width for every time pill in this transcript (nil: no line has a
    /// time), so hover and playback never shift a row's text.
    let timeColumnWidth: CGFloat?
    let isSavedPerson: Bool
    var nameColumnWidth: CGFloat = HomeMeetingTranscriptLineRow.nameColumnWidth
    let knownPeople: [SpeakerNameChoice]
    let knownPeopleVersion: UInt64?
    let onPlayRequested: () -> Void
    let onAssign: (HomeMeetingSpeakerAssignment, @escaping (Bool) -> Void) -> Void
    /// "Fix spelling…" or the speaker picker opened on this row.
    var onPopoverOpened: () -> Void = {}

    @State private var isHovering = false
    @State private var heardWord: HomeMeetingHeardWord?

    static let nameColumnWidth: CGFloat = 68
    static let glyphSlotSize: CGFloat = 9

    /// The speaker column for a whole transcript: its widest display name
    /// in the label's font, so no name is cut short below `maximum`.
    static func speakerColumnWidth(for lines: [HomeMeetingTranscriptLine], maximum: CGFloat) -> CGFloat {
        var seen = Set<String>()
        var widest: CGFloat = 0
        let font = TextRole.body.nsFont(weight: .semibold)
        for line in lines where !line.speaker.isEmpty {
            let name = line.identity.displayName
            guard seen.insert(name).inserted else { continue }
            widest = max(widest, (name as NSString).size(withAttributes: [.font: font]).width)
        }
        return CGFloat(MeetingPagePresentation.nameColumnWidth(widestName: Double(widest), maximum: Double(maximum)))
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.index == rhs.index
            && lhs.isActive == rhs.isActive
            && lhs.isPlaying == rhs.isPlaying
            && lhs.timeColumnWidth == rhs.timeColumnWidth
            && lhs.isSavedPerson == rhs.isSavedPerson
            && lhs.nameColumnWidth == rhs.nameColumnWidth
            && lhs.startSeconds == rhs.startSeconds
            && lhs.meetingID == rhs.meetingID
            && lhs.transcriptURL == rhs.transcriptURL
            && lhs.audio?.id == rhs.audio?.id
            && lhs.line == rhs.line else {
            return false
        }
        if let lhsVersion = lhs.knownPeopleVersion, let rhsVersion = rhs.knownPeopleVersion {
            return lhsVersion == rhsVersion
        }
        guard lhs.knownPeople.count == rhs.knownPeople.count else { return false }
        let sameStorage = lhs.knownPeople.withUnsafeBufferPointer { lhsBuf in
            rhs.knownPeople.withUnsafeBufferPointer { rhsBuf in
                lhsBuf.baseAddress == rhsBuf.baseAddress
            }
        }
        return sameStorage || lhs.knownPeople == rhs.knownPeople
    }

    var body: some View {
        let playableStart = audio != nil ? startSeconds : nil
        let accentColor = HomeMeetingRailInk.accent(for: line)

        HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 1, style: .continuous)
                .fill(accentColor)
                .frame(width: 2, height: 15)
                .padding(.top, 2)
                .opacity(isActive ? 1 : 0)

            if let timeColumnWidth {
                if let startSeconds {
                    timeControl(
                        playableStart: playableStart,
                        clock: MeetingAudioPlayback.clockText(startSeconds),
                        width: timeColumnWidth
                    )
                } else {
                    // Untimed line in a timed transcript keeps the column.
                    Color.clear.frame(width: timeColumnWidth, height: 1)
                }
            }

            if !line.speaker.isEmpty {
                QuietMeetingSpeakerLabel(
                    identity: line.identity,
                    knownPeopleProvider: { knownPeople },
                    isSavedPerson: isSavedPerson,
                    columnWidth: nameColumnWidth,
                    onAssign: onAssign,
                    onPickerOpened: onPopoverOpened
                )
            }

            // AppKit text, so right-click shows "Fix spelling…" over the words.
            HomeMeetingSelectableText(text: line.text, dimmed: !isActive) { selection in
                heardWord = HomeMeetingHeardWord(
                    heard: selection.word,
                    spot: MisheardWordSpot(lineIndex: index, lineTime: line.time, lineText: line.text, range: selection.range),
                    names: knownPeople.map(\.displayName)
                )
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous)
                .fill(isActive ? DesignTokens.fillStrong : Color.clear)
        )
        .popover(item: $heardWord, arrowEdge: .bottom) { word in
            HomeMeetingFixSpellingPopover(word: word, transcriptURL: transcriptURL) { heardWord = nil }
        }
        .onChange(of: heardWord != nil) { _, isOpen in
            if isOpen { onPopoverOpened() }
        }
    }

    /// The timestamp is the play control. Without retained audio it is plain
    /// text; with audio it is a pill (play glyph on hover, solid with a level
    /// indicator on the playing line). Clicking the text does nothing. The
    /// pill is one fixed width per transcript and always lays out its glyph
    /// slot, so hover and playback never move the digits or the line's text.
    /// Only the pill tracks hover, so pointing at the text changes nothing.
    @ViewBuilder
    private func timeControl(playableStart: TimeInterval?, clock: String, width: CGFloat) -> some View {
        if let start = playableStart {
            Button {
                play(from: start)
            } label: {
                HStack(spacing: 4) {
                    ZStack {
                        if isActive && isPlaying {
                            HomeMeetingLevelIndicator(color: LibraryTokens.ink)
                        } else {
                            Image(systemName: "play.fill")
                                .font(DesignTokens.IconSize.chevron.font(weight: .bold))
                                .opacity(isHovering || isActive ? 1 : 0)
                        }
                    }
                    .frame(width: Self.glyphSlotSize, height: Self.glyphSlotSize)
                    Text(clock).monospacedDigit().lineLimit(1)
                }
                .font(TextRole.small.font())
                .foregroundStyle(isActive ? LibraryTokens.ink : (isHovering ? LibraryTokens.ink2 : LibraryTokens.ink3))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .frame(width: width, alignment: .leading)
                .background(
                    Capsule()
                        .fill(isActive ? DesignTokens.fillStrong : (isHovering ? DesignTokens.fill : Color.clear))
                )
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .onHover { isHovering = $0 }
            .help(HomeMeetingCardPresentation.playFromLabel(clock))
            .accessibilityLabel(Text(HomeMeetingCardPresentation.playFromLabel(clock)))
            .accessibilityValue(Text(HomeMeetingCardPresentation.lineTimeAccessibilityValue(
                isActive: isActive,
                isPlaying: isPlaying
            )))
            .accessibilityAddTraits(isActive ? .isSelected : [])
            .accessibilityIdentifier("transcripted.home.expansion.timestamp.\(index)")
        } else {
            Text(clock)
                .font(TextRole.small.font())
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(LibraryTokens.ink3)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .frame(width: width, alignment: .leading)
        }
    }

    private func play(from start: TimeInterval) {
        guard let audio else { return }
        onPlayRequested()
        MeetingAudioPlayback.shared.play(
            audio,
            from: start,
            rowSourceStem: line.identity.channel.map(Self.retainedAudioStem(for:))
        )
    }

    private static func retainedAudioStem(for channel: HomeMeetingSpeakerChannel) -> String {
        switch channel {
        case .mic: return "microphone"
        case .system: return "system_audio"
        }
    }
}

/// Three small bars that bounce while the line plays. Lives only in the
/// playing row, so its timeline never touches the other rows. The timeline
/// pauses whenever nobody can see it: Reduce Motion, the row scrolled out of
/// the transcript, or the window hidden, minimized or fully covered.
private struct HomeMeetingLevelIndicator: View {
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isOnScreen = false
    @State private var isInViewport = true
    @State private var isWindowVisible = true

    var body: some View {
        let paused = reduceMotion || !isOnScreen || !isInViewport || !isWindowVisible
        TimelineView(.animation(minimumInterval: 1.0 / 20, paused: paused)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(alignment: .bottom, spacing: 1.5) {
                ForEach(0..<3, id: \.self) { bar in
                    let phase = reduceMotion ? 0.6 : (sin(t * 6 + Double(bar) * 1.7) + 1) / 2
                    RoundedRectangle(cornerRadius: 0.75)
                        .fill(color)
                        .frame(width: 2, height: 3 + 6 * phase)
                }
            }
            .frame(width: 9, height: 9, alignment: .bottom)
        }
        .onAppear { isOnScreen = true }
        .onDisappear { isOnScreen = false }
        .onScrollVisibilityChange(threshold: 0.01) { visible in
            if isInViewport != visible { isInViewport = visible }
        }
        .background(HomeMeetingWindowVisibilityReader(isVisible: $isWindowVisible))
        .accessibilityHidden(true)
    }
}

/// Reports whether the hosting window is actually on screen (not ordered
/// out, minimized or fully covered), from AppKit's occlusion state.
private struct HomeMeetingWindowVisibilityReader: NSViewRepresentable {
    @Binding var isVisible: Bool

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onChange = { visible in
            if isVisible != visible { isVisible = visible }
        }
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.onChange = { visible in
            if isVisible != visible { isVisible = visible }
        }
    }

    /// Selector-based observing: AppKit drops it when the view goes away,
    /// so there's no deinit bookkeeping.
    final class ProbeView: NSView {
        var onChange: ((Bool) -> Void)?
        private weak var observedWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            if let observedWindow {
                center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: observedWindow)
            }
            observedWindow = window
            guard let window else { return }
            center.addObserver(
                self,
                selector: #selector(occlusionChanged),
                name: NSWindow.didChangeOcclusionStateNotification,
                object: window
            )
            // Not inside SwiftUI's update pass, which this may run during.
            DispatchQueue.main.async { [weak self] in self?.report() }
        }

        @objc private func occlusionChanged(_ note: Notification) {
            report()
        }

        private func report() {
            guard let window else { return }
            onChange?(window.occlusionState.contains(.visible) && !window.isMiniaturized)
        }
    }
}
