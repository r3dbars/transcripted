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
    let showsAllLines: Bool
    let knownPeople: [SpeakerNameChoice]
    let savedSpeakerIDs: Set<UUID>
    /// Monotonic speaker-profile version so `HomeMeetingTranscriptLineRow.==`
    /// invalidates stale autocomplete closures in O(1) when profiles change.
    var knownPeopleVersion: UInt64? = nil
    /// Live active line index while scrubbing the rail above, or nil when not scrubbing.
    var scrubActiveLineIndex: Int? = nil
    let onToggle: () -> Void
    let onShowAll: () -> Void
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
                        Text(text)
                            .font(LibraryTokens.body)
                            .foregroundStyle(LibraryTokens.ink)
                            .lineSpacing(3)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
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
                    .font(.system(size: 9, weight: .semibold))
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
        .accessibilityLabel(Text(isShown ? "Collapse transcript" : "Expand transcript"))
        .accessibilityIdentifier("transcripted.home.meeting.show-more")
    }
}

// MARK: - Transcript line

private struct HomeMeetingTranscriptLineRow: View, Equatable {
    let meetingID: String
    let transcriptURL: URL
    let line: HomeMeetingTranscriptLine
    let index: Int
    let audio: MeetingAudioAttachment?
    let startSeconds: TimeInterval?
    let isActive: Bool
    let isSavedPerson: Bool
    let knownPeople: [SpeakerNameChoice]
    let knownPeopleVersion: UInt64?
    let onPlayRequested: () -> Void
    let onAssign: (HomeMeetingSpeakerAssignment, @escaping (Bool) -> Void) -> Void

    @State private var isHovering = false
    /// The open word-fix popover, or nil.
    @State private var wordFix: MeetingWordFixModel?

    static let nameColumnWidth: CGFloat = 68
    static let timeSlotWidth: CGFloat = 52

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.index == rhs.index
            && lhs.isActive == rhs.isActive
            && lhs.isSavedPerson == rhs.isSavedPerson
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
        let clock = playableStart.map(MeetingAudioPlayback.clockText)
        let accentColor = HomeMeetingRailInk.accent(for: line)

        HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 1, style: .continuous)
                .fill(accentColor)
                .frame(width: 2, height: 15)
                .padding(.top, 2)
                .opacity(isActive ? 1 : 0)

            if !line.speaker.isEmpty {
                QuietMeetingSpeakerLabel(
                    identity: line.identity,
                    knownPeopleProvider: { knownPeople },
                    isSavedPerson: isSavedPerson,
                    columnWidth: Self.nameColumnWidth,
                    showsChevronAtRest: false,
                    onAssign: onAssign
                )
            }

            // Each word is a link that opens the word-fix popover; tinted
            // like the text so the line reads the same. Drag still selects.
            let textColor = isActive ? LibraryTokens.ink : LibraryTokens.ink.opacity(0.86)
            Text(Self.clickableWords(in: line.text))
                .font(LibraryTokens.body)
                .foregroundStyle(textColor)
                .tint(textColor)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .environment(\.openURL, OpenURLAction { url in
                    guard url.scheme == Self.wordLinkScheme else { return .systemAction }
                    openWordFix(url)
                    return .handled
                })
                // VoiceOver reads the line as text, not as one link per word.
                .accessibilityLabel(Text(line.text))
                .popover(
                    isPresented: Binding(
                        get: { wordFix != nil },
                        set: { if !$0 { wordFix = nil } }
                    ),
                    arrowEdge: .bottom
                ) {
                    if let wordFix {
                        MeetingWordFixPopover(model: wordFix) { self.wordFix = nil }
                    }
                }

            if let clock, let start = playableStart {
                Button {
                    play(from: start)
                } label: {
                    Text(isHovering ? "\u{25B6}\u{FE0E} \(clock)" : clock)
                        .font(TextRole.small.font())
                        .monospacedDigit()
                        .foregroundStyle(isActive ? LibraryTokens.ink : (isHovering ? LibraryTokens.ink2 : LibraryTokens.ink3))
                        .frame(width: Self.timeSlotWidth, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
                .help("Play from \(clock)")
                .accessibilityHidden(true)
                .accessibilityIdentifier("transcripted.home.expansion.timestamp.\(index)")
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous)
                .fill(
                    isActive
                        ? DesignTokens.fillStrong
                        : (isHovering && playableStart != nil ? DesignTokens.fill : Color.clear)
                )
        )
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .modifier(LinePlayAccessibilityAction(clock: clock) {
            if let start = playableStart { play(from: start) }
        })
    }

    private static let wordLinkScheme = "transcripted-word-fix"

    /// The line with every word as an in-app link carrying its UTF-16 range.
    private static func clickableWords(in text: String) -> AttributedString {
        let ns = text as NSString
        var result = AttributedString()
        var cursor = 0
        for range in MeetingTranscriptWordFix.wordRanges(in: text) {
            if range.location > cursor {
                result += AttributedString(ns.substring(with: NSRange(location: cursor, length: range.location - cursor)))
            }
            var word = AttributedString(ns.substring(with: range))
            word.link = URL(string: "\(wordLinkScheme):\(range.location)-\(range.length)")
            result += word
            cursor = NSMaxRange(range)
        }
        if cursor < ns.length {
            result += AttributedString(ns.substring(from: cursor))
        }
        return result
    }

    private func openWordFix(_ url: URL) {
        guard url.scheme == Self.wordLinkScheme else { return }
        let parts = url.absoluteString
            .dropFirst(Self.wordLinkScheme.count + 1)
            .split(separator: "-")
            .compactMap { Int($0) }
        guard parts.count == 2, parts[1] > 0,
              parts[0] + parts[1] <= (line.text as NSString).length else { return }
        wordFix = MeetingWordFixModel(
            spot: MeetingWordFixSpot(
                lineIndex: index,
                lineText: line.text,
                wordRange: NSRange(location: parts[0], length: parts[1])
            ),
            transcriptURL: transcriptURL
        )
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

private struct LinePlayAccessibilityAction: ViewModifier {
    let clock: String?
    let action: () -> Void

    func body(content: Content) -> some View {
        if let clock {
            content.accessibilityAction(named: Text("Play from \(clock)"), action)
        } else {
            content
        }
    }
}
