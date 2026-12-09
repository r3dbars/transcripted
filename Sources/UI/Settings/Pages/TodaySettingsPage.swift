import SwiftUI

/// The Stats page (kept under the `.today` route for stable automation ids
/// and analytics continuity). One switch keeps your dictation and your
/// meetings apart; each shows a big all-time number, today / week / month
/// and streak figures, a one-year heatmap, and personal records. Pure view
/// assembly: every number comes from `StatsBuilder`, built off-main in
/// `TodayViewModel`, with zero per-minute timers.
struct TodaySettingsPage: View {
    @ObservedObject var todayViewModel: TodayViewModel
    let onStartMeeting: () -> Void
    let onImportAudioFile: () -> Void
    /// The person's own dictation key and behavior, for the empty state.
    let keyHint: TodayKeyHint
    let meetingShortcut: String?
    let setupChecklist: TodaySetupChecklistState
    let onSetupStep: (TodaySetupStep) -> Void
    let onDismissSetup: () -> Void
    let isRecordingMeeting: Bool

    /// The person's pick, or the default the first loaded library set: a
    /// meetings-only library opens on Meetings instead of an empty Dictation
    /// view, and stays there while the page is open.
    @State private var streamSelection = StatsStreamSelection()

    private var stream: StatsStream {
        streamSelection.stream(for: overview)
    }

    private var snapshot: TodaySnapshot { todayViewModel.snapshot }
    private var overview: StatsOverview { snapshot.overview }

    /// Nothing saved yet, ever (as far as the last read knows).
    private var isFirstDay: Bool {
        todayViewModel.hasLoaded && !overview.hasAnyCapture && snapshot.recent.isEmpty && !isRecordingMeeting
    }

    /// Only before the first load: a later background refresh keeps the
    /// first-day intro (or the numbers) on screen instead of blinking.
    private var isLoading: Bool {
        !todayViewModel.hasLoaded && !overview.hasAnyCapture && snapshot.recent.isEmpty
            && todayViewModel.isRefreshing && !isRecordingMeeting
    }

    /// The stream summary is on screen, so its switch must be too.
    private var showsStreams: Bool {
        !isLoading && !isFirstDay && (todayViewModel.hasLoaded || overview.hasAnyCapture)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            header

            if isLoading {
                loading
            } else if isFirstDay {
                TodayFirstDayIntro(
                    hint: keyHint,
                    meetingShortcut: meetingShortcut,
                    showsTranscribeFile: !setupChecklist.isShown,
                    onStartMeeting: onStartMeeting,
                    onImportAudioFile: onImportAudioFile
                )
            } else if showsStreams {
                StatsStreamContent(
                    summary: overview.summary(for: stream),
                    playsIntro: !todayViewModel.hasPlayedStatsIntro,
                    onIntroStarted: { todayViewModel.hasPlayedStatsIntro = true }
                )
            } else {
                loading
            }

            if todayViewModel.hasLoaded && setupChecklist.isShown {
                TodaySetupChecklist(state: setupChecklist, onStep: onSetupStep, onDismiss: onDismissSetup)
                    .padding(.top, isFirstDay ? 6 : 4)
            }
        }
        .overlay(alignment: .topLeading) {
            TodayDayRollover(storedDay: snapshot.builtAt) {
                todayViewModel.refresh(force: true)
            }
            .allowsHitTesting(false)
        }
        .onAppear { settleDefaultStream() }
        .onChange(of: todayViewModel.hasLoaded) { _, _ in settleDefaultStream() }
        .onChange(of: overview.hasAnyCapture) { _, _ in settleDefaultStream() }
        .onDisappear { streamSelection.pageDisappeared() }
        .accessibilityIdentifier("transcripted.today.page")
    }

    private func settleDefaultStream() {
        streamSelection.observe(overview, hasLoaded: todayViewModel.hasLoaded)
    }

    private var loading: some View {
        Text("Loading…")
            .font(LibraryTokens.meta)
            .foregroundStyle(LibraryTokens.ink3)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            Text("Stats")
                .font(LibraryTokens.title)
                .foregroundStyle(LibraryTokens.ink)
                .frame(maxWidth: .infinity, alignment: .leading)

            if showsStreams {
                StatsStreamControl(selection: Binding(get: { stream }, set: { streamSelection.chosen = $0 }))
            }
        }
    }
}

// MARK: - Content

/// Headline, figures, heatmap and records for one stream.
private struct StatsStreamContent: View {
    let summary: StatsStreamSummary
    let playsIntro: Bool
    let onIntroStarted: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var headlineProgress: Double

    init(summary: StatsStreamSummary, playsIntro: Bool, onIntroStarted: @escaping () -> Void) {
        self.summary = summary
        self.playsIntro = playsIntro
        self.onIntroStarted = onIntroStarted
        _headlineProgress = State(initialValue: playsIntro ? 0 : 1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headline
                .padding(.bottom, 6)
            subline
                .padding(.bottom, 20)
            StatsFigureRow(figures: summary.figures)
                .padding(.bottom, 18)
            StatsHeatmapCard(heatmap: summary.heatmap, stream: summary.stream, playsIntro: playsIntro)
                .zIndex(2)
            if !summary.records.isEmpty {
                StatsRecordsCard(records: summary.records)
                    .padding(.top, 12)
            }
        }
        .onAppear {
            onIntroStarted()
            guard headlineProgress < 1 else { return }
            if reduceMotion {
                headlineProgress = 1
            } else {
                withAnimation(.easeOut(duration: 0.9)) { headlineProgress = 1 }
            }
        }
    }

    private var headline: some View {
        HStack(alignment: .lastTextBaseline, spacing: 12) {
            StatsCountingNumber(target: summary.headline, progress: headlineProgress)
                .font(.system(size: 46, weight: .semibold))
                .tracking(-1)
                .monospacedDigit()
                .foregroundStyle(LibraryTokens.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .contentTransition(.numericText(value: Double(summary.headline)))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: summary.headline)
            Text(summary.headlineUnit)
                .font(.system(size: 15))
                .foregroundStyle(LibraryTokens.ink2)
                .lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(TodayFormatterCache.decimalString(summary.headline)) \(summary.headlineUnit)")
        .accessibilityIdentifier("transcripted.today.headline")
    }

    private var subline: some View {
        let parts = summary.subline
        let emphasis = Text(parts.emphasis).fontWeight(.semibold).foregroundStyle(LibraryTokens.ink)
        return Text("\(Text(parts.lead))\(emphasis)\(Text(parts.trail))")
            .font(.system(size: 13))
            .monospacedDigit()
            .foregroundStyle(LibraryTokens.ink2)
            .accessibilityLabel(parts.plainText)
    }
}

/// Text that counts from zero to `target` as `progress` animates 0 → 1.
private struct StatsCountingNumber: View, Animatable {
    let target: Int
    var progress: Double

    nonisolated var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        Text(TodayFormatterCache.decimalString(Int((Double(target) * min(1, max(0, progress))).rounded())))
    }
}

/// Today · This week · This month · Streak, between two hairlines.
private struct StatsFigureRow: View {
    let figures: [StatsFigure]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(figures.enumerated()), id: \.element.id) { index, figure in
                VStack(alignment: .leading, spacing: 3) {
                    Text(figure.label)
                        .font(.system(size: 11))
                        .foregroundStyle(LibraryTokens.ink3)
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(figure.value)
                            .font(.system(size: 17, weight: .semibold))
                            .tracking(-0.2)
                            .foregroundStyle(LibraryTokens.ink)
                            .contentTransition(.numericText())
                        if !figure.unit.isEmpty {
                            Text(figure.unit)
                                .font(.system(size: 12))
                                .foregroundStyle(LibraryTokens.ink3)
                        }
                    }
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                }
                .padding(.vertical, 11)
                .padding(.leading, index == 0 ? 0 : 14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .leading) {
                    if index > 0 {
                        Rectangle().fill(LibraryTokens.hairline).frame(width: 1)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(figure.label)
                .accessibilityValue("\(figure.value) \(figure.unit)")
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: figures)
        .overlay(alignment: .top) { Rectangle().fill(LibraryTokens.hairline).frame(height: 1) }
        .overlay(alignment: .bottom) { Rectangle().fill(LibraryTokens.hairline).frame(height: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.today.figures")
    }
}

/// Personal records in two columns.
private struct StatsRecordsCard: View {
    let records: [StatsRecord]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("PERSONAL RECORDS")
                .font(LibraryTokens.label)
                .tracking(LibraryTokens.labelTracking)
                .foregroundStyle(LibraryTokens.ink3)
                .padding(.bottom, 4)
            LazyVGrid(
                columns: [GridItem(.flexible(), spacing: 24), GridItem(.flexible())],
                alignment: .leading,
                spacing: 0
            ) {
                ForEach(Array(records.enumerated()), id: \.element.id) { index, record in
                    row(record)
                        .overlay(alignment: .top) {
                            if index >= 2 {
                                Rectangle().fill(LibraryTokens.hairline).frame(height: 1)
                            }
                        }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .statsCardSurface()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.today.records")
    }

    private func row(_ record: StatsRecord) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(record.title)
                .font(.system(size: 12.5))
                .foregroundStyle(LibraryTokens.ink2)
                .lineLimit(1)
            Spacer(minLength: 8)
            Text(record.value)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(LibraryTokens.ink)
                .lineLimit(1)
            Text(record.detail)
                .font(.system(size: 11))
                .foregroundStyle(LibraryTokens.ink3)
                .lineLimit(1)
                .frame(minWidth: 44, alignment: .trailing)
        }
        .monospacedDigit()
        .padding(.vertical, 9)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(record.title)
        .accessibilityValue("\(record.value), \(record.detail)")
    }
}

/// Dictation | Meetings, with a raised thumb that slides between them.
private struct StatsStreamControl: View {
    @Binding var selection: StatsStream

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var thumb

    private static let trackInset: CGFloat = 3

    var body: some View {
        HStack(spacing: 2) {
            ForEach(StatsStream.allCases) { stream in
                let isSelected = selection == stream
                Button {
                    if reduceMotion {
                        selection = stream
                    } else {
                        withAnimation(.easeOut(duration: 0.2)) { selection = stream }
                    }
                } label: {
                    Text(stream.title)
                        .font(TextRole.meta.font(weight: .medium))
                        .foregroundStyle(isSelected ? LibraryTokens.ink : LibraryTokens.ink2)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous)
                                    .fill(HomeMeetingCardSurface.fill)
                                    .shadow(color: .black.opacity(0.08), radius: 1, y: 1)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous)
                                            .strokeBorder(LibraryTokens.hairline, lineWidth: 0.5)
                                    )
                                    .matchedGeometryEffect(id: "thumb", in: thumb)
                            }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous))
                }
                .buttonStyle(PressScaleButtonStyle())
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier("transcripted.today.stream.\(stream.rawValue)")
            }
        }
        .padding(Self.trackInset)
        .background(
            RoundedRectangle(cornerRadius: LibraryTokens.radiusControl + Self.trackInset, style: .continuous)
                .fill(LibraryTokens.raisedFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: LibraryTokens.radiusControl + Self.trackInset, style: .continuous)
                .stroke(LibraryTokens.raisedStroke, lineWidth: 0.5)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.today.stream")
    }
}
