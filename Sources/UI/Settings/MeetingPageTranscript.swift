import SwiftUI
import TranscriptedCore

// The meeting page below its fixed top bar: one scroll view of its own (the
// page's title, summary and speakers, then every transcript line) and the
// player fixed under it at the bottom of the window, so lines never slide
// beneath the player; they fade out just above it. While audio plays the page
// follows the spoken line, and moves only when that line leaves the calm
// reading band (`MeetingPagePresentation.needsFollowScroll`), so it doesn't
// shift on every line. Scrolling by hand stops following until "Follow
// along", Play, a clicked time, a skip or a scrub brings it back.

/// A line's scroll id on the page, apart from the list's row ids. It is also
/// the `ForEach` id: a lazy stack can only scroll to a line it hasn't drawn
/// yet by the `ForEach` id, never by an `.id()` on the row.
struct MeetingPageLineID: Hashable {
    let index: Int
}

/// Where the page's lines and its viewport sit, read only when following
/// decides whether to scroll. A plain reference, so layout and scrolling
/// never re-render the transcript.
@MainActor
final class MeetingPageFollowGeometry {
    var lineFrames: [Int: ClosedRange<CGFloat>] = [:]
    /// Lines a lazy stack has drawn right now. It can move a line it no
    /// longer draws, so only a drawn line's frame says where it is.
    var drawnLines: Set<Int> = []
    var visibleRect: CGRect = .zero
}

struct MeetingPageTranscript<Header: View>: View {
    let item: RecentMeetingItem
    let preview: HomeMeetingPreview?
    let knownPeople: [SpeakerNameChoice]
    let savedSpeakerIDs: Set<UUID>
    var knownPeopleVersion: UInt64? = nil
    /// True once the big title has scrolled away, so the top bar shows it.
    @Binding var showsCompactTitle: Bool
    let onAssignSpeakers: ([HomeMeetingSpeakerAssignment], @escaping (Bool) -> Void) -> Void
    /// The page's title, summary and speakers, scrolled with the lines.
    @ViewBuilder let header: () -> Header

    @ObservedObject private var playback = MeetingAudioPlayback.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scrubActiveLineIndex: Int?
    @State private var playheadLineIndex: Int?
    @State private var lastHandledJumpGeneration: UInt64 = 0
    @State private var sameLineJumpNonce: UInt64 = 0
    @State private var fallbackHeardWord: HomeMeetingHeardWord?
    /// The reader scrolled away while audio played; "Follow along" undoes it.
    @State private var followPaused = false
    @State private var speakerColumnWidth: CGFloat = HomeMeetingTranscriptLineRow.nameColumnWidth
    @State private var followGeometry = MeetingPageFollowGeometry()

    private typealias P = HomeMeetingCardPresentation
    private typealias Page = MeetingPagePresentation

    private static var contentSpace: String { "transcripted.home.meeting-page.content" }

    private var content: HomeMeetingPreviewContent? {
        guard let preview, preview.readError == nil else { return nil }
        return preview.content
    }

    private var timed: HomeMeetingTimedLines {
        guard let preview, preview.readError == nil else { return .empty }
        return preview.timed
    }

    private var isAudioActiveHere: Bool {
        guard let audio = item.audio else { return false }
        return playback.isActive(audio)
    }

    private var isPlayingHere: Bool { isAudioActiveHere && playback.isPlaying }

    private var activeLineIndex: Int? {
        if let scrubActiveLineIndex { return scrubActiveLineIndex }
        guard isAudioActiveHere else { return nil }
        return playheadLineIndex
    }

    private var laysOutEagerly: Bool {
        Page.laysOutEagerly(lineCount: content?.transcriptLines.count ?? 0)
    }

    @discardableResult
    private func refreshPlayheadLine(at time: TimeInterval? = nil) -> Int? {
        let index: Int?
        if let audio = item.audio, playback.isActive(audio) {
            index = timed.activeIndex(at: time ?? playback.currentPlaybackTime(for: audio))
        } else {
            index = nil
        }
        if index != playheadLineIndex { playheadLineIndex = index }
        return index
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        header()
                        transcriptLabel
                            .padding(.top, 28)
                            .padding(.bottom, 8)
                        lines
                    }
                    .padding(.bottom, 32)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .coordinateSpace(.named(Self.contentSpace))
                }
                // The shell's own scroll view is switched off under the page.
                .scrollDisabled(false)
                .contentMargins(.trailing, 10, for: .scrollContent)
                .onScrollPhaseChange { _, newPhase in
                    // Only the reader's hand makes these phases; the page's
                    // own `scrollTo` animates without them.
                    guard newPhase == .interacting || newPhase == .decelerating else { return }
                    if isAudioActiveHere, !followPaused { followPaused = true }
                }
                .onScrollGeometryChange(for: CGRect.self) { geometry in
                    geometry.visibleRect
                } action: { _, rect in
                    followGeometry.visibleRect = rect
                }
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentOffset.y > Page.compactTitleOffset
                } action: { _, scrolledAway in
                    if showsCompactTitle != scrolledAway { showsCompactTitle = scrolledAway }
                }
                .overlay(alignment: .bottom) {
                    bottomEdge(proxy)
                }
                .onChange(of: scrubActiveLineIndex) { _, newScrub in
                    guard let newScrub else { return }
                    followPaused = false
                    follow(proxy, to: newScrub, from: nil, force: true)
                }
                .onChange(of: sameLineJumpNonce) { _, _ in
                    guard isAudioActiveHere, let current = activeLineIndex else { return }
                    follow(proxy, to: current, from: nil, force: false)
                }
                .onChange(of: playheadLineIndex) { oldIndex, newIndex in
                    guard let newIndex, scrubActiveLineIndex == nil, isAudioActiveHere, !followPaused else { return }
                    follow(proxy, to: newIndex, from: oldIndex, force: false)
                }
                .onChange(of: isPlayingHere) { _, playing in
                    guard playing else { return }
                    followPaused = false
                    guard let current = refreshPlayheadLine() else { return }
                    follow(proxy, to: current, from: nil, force: false)
                }
            }

            if let audio = item.audio {
                HomeMeetingInstrumentShell(
                    audio: audio,
                    fallbackDuration: P.durationSeconds(start: item.startDate, end: item.endDate),
                    timed: timed,
                    scrubActiveLineIndex: $scrubActiveLineIndex
                )
                .padding(.top, 8)
                .accessibilityIdentifier("transcripted.home.meeting-page.player")
            }
        }
        .onReceive(playback.clock.$time) { time in
            guard isAudioActiveHere else { return }
            let previousLine = playheadLineIndex
            let jumpGeneration = playback.clock.jumpGeneration
            let wasExplicitJump = jumpGeneration != lastHandledJumpGeneration
            if wasExplicitJump {
                lastHandledJumpGeneration = jumpGeneration
                if followPaused { followPaused = false }
            }
            let nextLine = refreshPlayheadLine(at: time)
            // A jump that lands on the line already highlighted doesn't
            // change it, so check its place once by hand.
            if wasExplicitJump, nextLine != nil, nextLine == previousLine {
                sameLineJumpNonce &+= 1
            }
        }
        .onAppear {
            lastHandledJumpGeneration = playback.clock.jumpGeneration
            refreshPlayheadLine()
        }
        .onChange(of: isAudioActiveHere) { _, active in
            if !active, followPaused { followPaused = false }
            refreshPlayheadLine()
        }
        .onChange(of: timed.identity) { _, _ in refreshPlayheadLine() }
        .onChange(of: preview?.content.transcriptLines.count, initial: true) { _, _ in
            speakerColumnWidth = HomeMeetingTranscriptLineRow.speakerColumnWidth(
                for: content?.transcriptLines ?? [], maximum: 156
            )
        }
    }

    // MARK: Label, fade, Follow along

    private var transcriptLabel: some View {
        Text(Page.transcriptHeader(lineCount: content?.transcriptLines.count))
            .font(LibraryTokens.label)
            .tracking(TextRole.label.tracking)
            .textCase(.uppercase)
            .foregroundStyle(LibraryTokens.ink3)
            .accessibilityAddTraits(.isHeader)
    }

    /// Lines fade out just above the player instead of being cut, and the
    /// "Follow along" pill sits there while the reader has scrolled away.
    private func bottomEdge(_ proxy: ScrollViewProxy) -> some View {
        ZStack(alignment: .bottom) {
            LinearGradient(
                colors: [LibraryTokens.contentBackground.opacity(0), LibraryTokens.contentBackground],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 24)
            .allowsHitTesting(false)

            if followPaused && isPlayingHere {
                Button {
                    followPaused = false
                    guard let current = activeLineIndex else { return }
                    follow(proxy, to: current, from: nil, force: true)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.down.to.line.compact")
                            .font(DesignTokens.IconSize.chevron.font(weight: .semibold))
                        Text("Follow along")
                    }
                    .font(LibraryTokens.meta.weight(.medium))
                    .foregroundStyle(LibraryTokens.ink)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(LibraryTokens.ink.opacity(0.08)))
                    .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.bottom, 10)
                .help("Scroll back to the line that's playing")
                .accessibilityIdentifier("transcripted.home.meeting-page.follow")
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: followPaused && isPlayingHere)
    }

    // MARK: Lines

    @ViewBuilder
    private var lines: some View {
        if let preview, let readError = preview.readError {
            Text(readError)
                .font(LibraryTokens.body)
                .foregroundStyle(LibraryTokens.attention)
                .padding(.vertical, 6)
        } else if let content {
            if content.transcriptLines.isEmpty {
                let text = content.fallbackText.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty {
                    Text("This meeting has no transcript text.")
                        .font(LibraryTokens.body)
                        .foregroundStyle(LibraryTokens.ink3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    HomeMeetingSelectableText(text: text) { selection in
                        fallbackHeardWord = HomeMeetingHeardWord(heard: selection.word)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .popover(item: $fallbackHeardWord, arrowEdge: .bottom) { word in
                        HomeMeetingFixSpellingPopover(word: word, transcriptURL: item.transcriptURL) {
                            fallbackHeardWord = nil
                        }
                    }
                }
            } else if laysOutEagerly {
                // Laid out at once, so following scrolls to exact places.
                VStack(alignment: .leading, spacing: 2) {
                    rows(content.transcriptLines)
                }
            } else {
                LazyVStack(alignment: .leading, spacing: 2) {
                    rows(content.transcriptLines)
                }
            }
        } else {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Loading transcript\u{2026}")
            }
            .font(LibraryTokens.meta)
            .foregroundStyle(LibraryTokens.ink3)
            .padding(.vertical, 10)
        }
    }

    private func rows(_ all: [HomeMeetingTranscriptLine]) -> some View {
        let starts = timed.starts
        let active = activeLineIndex
        let playsActiveLine = isPlayingHere && scrubActiveLineIndex == nil
        let timeColumnWidth = P.timeColumnWidth(
            longestClock: (timed.lastTimestamp ?? all.lazy.compactMap(\.startSeconds).max())
                .map(MeetingAudioPlayback.clockText)
        )
        let geometry = followGeometry
        return ForEach(all.indices.map(MeetingPageLineID.init(index:)), id: \.self) { lineID in
            let index = lineID.index
            let line = all[index]
            HomeMeetingTranscriptLineRow(
                meetingID: item.id,
                transcriptURL: item.transcriptURL,
                line: line,
                index: index,
                audio: item.audio,
                startSeconds: index < starts.count ? starts[index] : line.startSeconds,
                isActive: index == active,
                isPlaying: index == active && playsActiveLine,
                timeColumnWidth: timeColumnWidth,
                isSavedPerson: line.identity.persistentSpeakerID.map(savedSpeakerIDs.contains) ?? false,
                nameColumnWidth: speakerColumnWidth,
                knownPeople: knownPeople,
                knownPeopleVersion: knownPeopleVersion,
                onPlayRequested: { followPaused = false },
                onAssign: { assignment, completion in
                    onAssignSpeakers([assignment], completion)
                },
                // Following would scroll this row away, and a lazy stack that
                // stops drawing it takes the popover and its text along.
                onPopoverOpened: { if !laysOutEagerly, isAudioActiveHere { followPaused = true } }
            )
            .equatable()
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .named(Self.contentSpace))
            } action: { frame in
                geometry.lineFrames[index] = frame.minY...frame.maxY
            }
            .onAppear { geometry.drawnLines.insert(index) }
            .onDisappear { geometry.drawnLines.remove(index) }
        }
    }

    /// Brings the spoken line back into the reading band. Unforced follows
    /// leave a line that's already comfortably in view alone.
    private func follow(_ proxy: ScrollViewProxy, to index: Int, from oldIndex: Int?, force: Bool) {
        guard force || needsFollowScroll(to: index) else { return }
        // Only a drawn line has a place to glide to.
        if reduceMotion || !isDrawn(index) || Page.scrollIsJump(from: oldIndex, to: index) {
            scroll(proxy, to: index)
            if !laysOutEagerly { settle(proxy, on: index) }
        } else {
            withAnimation(.smooth(duration: 0.5)) { scroll(proxy, to: index) }
        }
    }

    private func isDrawn(_ index: Int) -> Bool {
        laysOutEagerly || followGeometry.drawnLines.contains(index)
    }

    private func needsFollowScroll(to index: Int) -> Bool {
        let frame = isDrawn(index) ? followGeometry.lineFrames[index] : nil
        let visible = followGeometry.visibleRect
        return Page.needsFollowScroll(
            lineTop: frame.map { Double($0.lowerBound) },
            lineBottom: frame.map { Double($0.upperBound) },
            visibleTop: Double(visible.minY),
            visibleHeight: Double(visible.height)
        )
    }

    private func scroll(_ proxy: ScrollViewProxy, to index: Int) {
        proxy.scrollTo(MeetingPageLineID(index: index), anchor: UnitPoint(x: 0, y: Page.followAnchorFraction))
    }

    /// A lazy jump lands by guessed row heights. Once the rows around the
    /// line are drawn, look again and correct it, unless the reader has
    /// scrolled away or the audio has moved on. A busy Mac can need longer
    /// to draw them, so a miss gets a few looks, each after a longer wait.
    private func settle(_ proxy: ScrollViewProxy, on index: Int) {
        Task { @MainActor in
            for wait in [80, 160, 320] {
                try? await Task.sleep(for: .milliseconds(wait))
                guard !followPaused, activeLineIndex == index, needsFollowScroll(to: index) else { return }
                scroll(proxy, to: index)
            }
        }
    }
}
