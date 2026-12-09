import Observation
import SwiftUI
import TranscriptedCore

// The meeting page's transcript: every line in the page's one scroll view
// (no nested scroller), the player pinned above it while the reader goes
// down the page. Clicking a line's time plays from there; while audio plays
// the page follows the spoken line, and stops following for a moment when
// the reader scrolls (`MeetingPageScrollActivity`, fed by the main window's
// scroll view). Rules: `MeetingPagePresentation`.

/// What the reader is doing with the main window's scroll view, so the
/// meeting page's transcript doesn't yank the page while they scroll. The
/// shell feeds it from `onScrollPhaseChange`; only the page's transcript
/// reads it, so a scroll redraws nothing else.
@MainActor
@Observable
final class MeetingPageScrollActivity {
    private(set) var isReaderScrolling = false
    private(set) var pausedUntil: Date = .distantPast
    /// The page's own last `scrollTo`, so its animation settling isn't
    /// mistaken for the reader.
    @ObservationIgnored private var lastProgrammaticScrollAt: Date = .distantPast

    func readerPhaseChanged(from oldPhase: ScrollPhase, to newPhase: ScrollPhase, now: Date = Date()) {
        let interacting = newPhase == .interacting || newPhase == .decelerating
        if isReaderScrolling != interacting { isReaderScrolling = interacting }
        if interacting {
            pausedUntil = now.addingTimeInterval(MeetingPagePresentation.readerScrollGraceSeconds)
        } else if oldPhase == .interacting || oldPhase == .decelerating,
                  newPhase == .idle,
                  now.timeIntervalSince(lastProgrammaticScrollAt) > 0.25 {
            pausedUntil = now.addingTimeInterval(MeetingPagePresentation.readerScrollGraceSeconds)
        }
    }

    /// Play, a jump or a scrub: follow again right away.
    func resumeFollowing() {
        if isReaderScrolling { isReaderScrolling = false }
        if pausedUntil != .distantPast { pausedUntil = .distantPast }
        lastProgrammaticScrollAt = Date()
    }

    func notePageScrolled() {
        lastProgrammaticScrollAt = Date()
    }

    var followsPlayhead: Bool {
        MeetingPagePresentation.followsPlayhead(isReaderScrolling: isReaderScrolling, pausedUntil: pausedUntil, now: Date())
    }
}

/// A line's scroll id on the page, apart from the list's row ids.
struct MeetingPageLineID: Hashable {
    let index: Int
}

struct MeetingPageTranscript: View {
    let item: RecentMeetingItem
    let preview: HomeMeetingPreview?
    let knownPeople: [SpeakerNameChoice]
    let savedSpeakerIDs: Set<UUID>
    var knownPeopleVersion: UInt64? = nil
    let onAssignSpeakers: ([HomeMeetingSpeakerAssignment], @escaping (Bool) -> Void) -> Void

    @ObservedObject private var playback = MeetingAudioPlayback.shared
    @Environment(MeetingPageScrollActivity.self) private var scrollActivity: MeetingPageScrollActivity?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scrubActiveLineIndex: Int?
    @State private var playheadLineIndex: Int?
    @State private var lastHandledJumpGeneration: UInt64 = 0
    @State private var sameLineJumpNonce: UInt64 = 0

    private typealias P = HomeMeetingCardPresentation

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

    private var canFollow: Bool { scrollActivity?.followsPlayhead ?? true }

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
        ScrollViewReader { proxy in
            LazyVStack(alignment: .leading, spacing: 2, pinnedViews: [.sectionHeaders]) {
                Section {
                    lines
                } header: {
                    header
                }
            }
            .onChange(of: scrubActiveLineIndex) { _, newScrub in
                guard let newScrub else { return }
                scrollActivity?.resumeFollowing()
                scroll(proxy, to: newScrub, immediate: true)
            }
            .onChange(of: sameLineJumpNonce) { _, _ in
                guard isAudioActiveHere, let current = activeLineIndex else { return }
                scroll(proxy, to: current, immediate: true)
            }
            .onChange(of: playheadLineIndex) { oldIndex, newIndex in
                guard let newIndex, scrubActiveLineIndex == nil, isAudioActiveHere, canFollow else { return }
                scroll(proxy, to: newIndex, immediate: MeetingPagePresentation.scrollIsJump(from: oldIndex, to: newIndex))
            }
            .onChange(of: isPlayingHere) { _, playing in
                guard playing else { return }
                scrollActivity?.resumeFollowing()
                guard let current = refreshPlayheadLine() else { return }
                scroll(proxy, to: current, immediate: true)
            }
        }
        .onReceive(playback.clock.$time) { time in
            guard isAudioActiveHere else { return }
            let previousLine = playheadLineIndex
            let jumpGeneration = playback.clock.jumpGeneration
            let wasExplicitJump = jumpGeneration != lastHandledJumpGeneration
            if wasExplicitJump {
                lastHandledJumpGeneration = jumpGeneration
                scrollActivity?.resumeFollowing()
            }
            let nextLine = refreshPlayheadLine(at: time)
            // A jump that lands on the line already highlighted doesn't
            // change it, so re-center once by hand.
            if wasExplicitJump, nextLine != nil, nextLine == previousLine {
                sameLineJumpNonce &+= 1
            }
        }
        .onAppear {
            lastHandledJumpGeneration = playback.clock.jumpGeneration
            refreshPlayheadLine()
        }
        .onChange(of: isAudioActiveHere) { _, _ in refreshPlayheadLine() }
        .onChange(of: timed.identity) { _, _ in refreshPlayheadLine() }
    }

    // MARK: Header: label and the pinned player

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(MeetingPagePresentation.transcriptHeader(lineCount: content?.transcriptLines.count))
                .font(LibraryTokens.label)
                .tracking(TextRole.label.tracking)
                .textCase(.uppercase)
                .foregroundStyle(LibraryTokens.ink3)
                .accessibilityAddTraits(.isHeader)
            if let audio = item.audio {
                HomeMeetingInstrumentShell(
                    audio: audio,
                    fallbackDuration: P.durationSeconds(start: item.startDate, end: item.endDate),
                    timed: timed,
                    scrubActiveLineIndex: $scrubActiveLineIndex
                )
            }
        }
        .padding(.top, 4)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Pinned over the lines as they scroll under it.
        .background(LibraryTokens.contentBackground)
        .accessibilityIdentifier("transcripted.home.meeting-page.player")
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
                Text(text.isEmpty ? "This meeting has no transcript text." : text)
                    .font(LibraryTokens.body)
                    .foregroundStyle(text.isEmpty ? LibraryTokens.ink3 : LibraryTokens.ink)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                let all = content.transcriptLines
                let starts = timed.starts
                let active = activeLineIndex
                ForEach(all.indices, id: \.self) { index in
                    let line = all[index]
                    HomeMeetingTranscriptLineRow(
                        meetingID: item.id,
                        line: line,
                        index: index,
                        audio: item.audio,
                        startSeconds: index < starts.count ? starts[index] : line.startSeconds,
                        isActive: index == active,
                        isSavedPerson: line.identity.persistentSpeakerID.map(savedSpeakerIDs.contains) ?? false,
                        knownPeople: knownPeople,
                        knownPeopleVersion: knownPeopleVersion,
                        onPlayRequested: { scrollActivity?.resumeFollowing() },
                        onAssign: { assignment, completion in
                            onAssignSpeakers([assignment], completion)
                        }
                    )
                    .equatable()
                    .id(MeetingPageLineID(index: index))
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

    private func scroll(_ proxy: ScrollViewProxy, to index: Int, immediate: Bool) {
        scrollActivity?.notePageScrolled()
        let target = MeetingPageLineID(index: index)
        if reduceMotion || immediate {
            proxy.scrollTo(target, anchor: .center)
        } else {
            withAnimation(.easeOut(duration: 0.18)) {
                proxy.scrollTo(target, anchor: .center)
            }
        }
    }
}
