import SwiftUI

/// The Stats page (kept under the `.today` route for stable automation ids
/// and analytics continuity): quiet-paper KPI cards across Today / 7 days /
/// 30 days / All time, an interactive 7-day activity bar strip, and streak &
/// capture-mix breakdowns with hover-for-detail. Pure view assembly; all disk
/// reads run off-main in `TodayViewModel` with zero per-minute timers.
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

    @State private var selectedRange: TodayStatsRange = .last7Days

    private var snapshot: TodaySnapshot { todayViewModel.snapshot }
    private var overview: TodayStatsOverview { snapshot.overview }
    private var summary: TodayRangeSummary { overview.summary(for: selectedRange) }

    /// Nothing saved yet, ever (as far as the last read knows).
    private var isFirstDay: Bool {
        todayViewModel.hasLoaded && !overview.hasAnyCapture && snapshot.recent.isEmpty && !isRecordingMeeting
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            header

            if !overview.hasAnyCapture && snapshot.recent.isEmpty && todayViewModel.isRefreshing && !isRecordingMeeting {
                Text("Loading…")
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink3)
            } else if isFirstDay {
                TodayFirstDayIntro(
                    hint: keyHint,
                    meetingShortcut: meetingShortcut,
                    showsTranscribeFile: !setupChecklist.isShown,
                    onStartMeeting: onStartMeeting,
                    onImportAudioFile: onImportAudioFile
                )
            } else if todayViewModel.hasLoaded || overview.hasAnyCapture {
                kpiGrid
                    .zIndex(2)
                StatsSevenDayCard(
                    days: overview.dailyActivity,
                    activeDaysLast7: overview.streak.activeDaysLast7,
                    showsWriting: overview.hasWriting
                )
                breakdownRow
            } else {
                Text("Loading…")
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink3)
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
        .accessibilityIdentifier("transcripted.today.page")
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            Text("Stats")
                .font(LibraryTokens.title)
                .foregroundStyle(LibraryTokens.ink)
                .frame(maxWidth: .infinity, alignment: .leading)

            if overview.hasAnyCapture {
                StatsRangeControl(selection: $selectedRange)
            }
        }
    }

    // MARK: Summary KPI cards

    private var kpiGrid: some View {
        HStack(spacing: 12) {
            StatsKPICard(
                label: "Meetings",
                value: TodayFormatterCache.decimalString(summary.meetings),
                detail: TodayCopy.meetingsDetail(for: summary),
                streamColor: LibraryTokens.meetingsStream,
                tooltipAlignment: .bottomLeading
            )
            StatsKPICard(
                label: "Meeting time",
                value: TodayCopy.duration(seconds: summary.meetingDurationSeconds),
                detail: TodayCopy.meetingTimeSubtitle(for: summary),
                streamColor: nil,
                tooltipAlignment: .bottom
            )
            StatsKPICard(
                label: "Dictations",
                value: TodayFormatterCache.decimalString(summary.dictations),
                detail: TodayCopy.dictationsDetail(for: summary),
                streamColor: LibraryTokens.dictationStream,
                tooltipAlignment: .bottom
            )
            StatsKPICard(
                label: "Words",
                value: TodayFormatterCache.decimalString(summary.totalWords),
                detail: TodayCopy.wordsDetail(for: summary),
                streamColor: nil,
                tooltipAlignment: .bottomTrailing
            )
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.today.kpis")
    }

    // MARK: Breakdowns

    private var breakdownRow: some View {
        HStack(alignment: .top, spacing: 12) {
            StatsStreakCard(streak: overview.streak, activeToday: overview.today.hasAnyCapture)
            StatsCaptureMixCard(
                segments: overview.captureMix(for: selectedRange),
                rangeTitle: selectedRange.title
            )
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Subviews

extension TodayRecentItem.Kind {
    var streamColor: Color {
        switch self {
        case .meeting: return LibraryTokens.meetingsStream
        case .dictation: return LibraryTokens.dictationStream
        case .writing: return LibraryTokens.writingStream
        }
    }
}

private extension View {
    /// The library card (Meetings and Dictations): the card fill and a
    /// whisper of shadow on light windows for depth; subtly lifts on hover.
    func statsCardSurface(isHovering: Bool = false) -> some View {
        self
            .background(
                RoundedRectangle(cornerRadius: LibraryTokens.radiusRaised, style: .continuous)
                    .fill(isHovering ? HomeMeetingCardSurface.liftedFill : HomeMeetingCardSurface.fill)
                    .shadow(color: HomeMeetingCardSurface.shadow, radius: 1, y: 1)
            )
            .overlay(
                RoundedRectangle(cornerRadius: LibraryTokens.radiusRaised, style: .continuous)
                    .strokeBorder(isHovering ? DesignTokens.hairline : Color.clear, lineWidth: 1)
            )
    }
}

/// Floating matte hover detail pill matching the scrub-rail and VoicePrint tooltips.
private struct StatsHoverPill: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(Color.white.opacity(0.92))
            .lineLimit(1)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous)
                    .fill(HomeMeetingCardSurface.tooltipFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
            .environment(\.colorScheme, .dark)
            .fixedSize()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Quiet segmented range switcher: Today | 7 days | 30 days | All time.
private struct StatsRangeControl: View {
    @Binding var selection: TodayStatsRange

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The gap between the track and a segment; the track's radius is the
    /// segment's plus this, so the corners stay concentric.
    private static let trackInset: CGFloat = 3

    var body: some View {
        HStack(spacing: 2) {
            ForEach(TodayStatsRange.allCases) { range in
                let isSelected = selection == range
                Button {
                    // Set without a page-wide animation; the fill below
                    // animates on its own, and the KPI numbers roll.
                    selection = range
                } label: {
                    // One weight for every segment, so the control keeps
                    // its width; the fill shows the selection.
                    Text(range.title)
                        .font(TextRole.meta.font(weight: .medium))
                        .foregroundStyle(isSelected ? LibraryTokens.ink : LibraryTokens.ink2)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous)
                                .fill(isSelected ? DesignTokens.fillStrong : Color.clear)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous))
                }
                .buttonStyle(PressScaleButtonStyle())
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier("transcripted.today.range.\(range.rawValue)")
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: selection)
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
        .accessibilityIdentifier("transcripted.today.range")
    }
}

private struct StatsKPICard: View {
    let label: String
    let value: String
    let detail: String
    let streamColor: Color?
    let tooltipAlignment: Alignment

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if let streamColor {
                    Circle()
                        .fill(streamColor)
                        .frame(width: 6, height: 6)
                }
                Text(label.uppercased())
                    .font(LibraryTokens.label)
                    .tracking(LibraryTokens.labelTracking)
                    .foregroundStyle(isHovering ? LibraryTokens.ink2 : LibraryTokens.ink3)
                    .lineLimit(1)
            }
            Text(value)
                .font(.system(size: 26, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(LibraryTokens.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                // A range switch rolls the digits instead of swapping them.
                .contentTransition(.numericText())
                .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: value)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .statsCardSurface(isHovering: isHovering)
        .contentShape(RoundedRectangle(cornerRadius: LibraryTokens.radiusRaised, style: .continuous))
        .overlay(alignment: tooltipAlignment) {
            if isHovering {
                StatsHoverPill(text: detail)
                    .alignmentGuide(.bottom) { d in d[.top] - 6 }
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -3)))
            }
        }
        .zIndex(isHovering ? 1 : 0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovering)
        .onHover { isHovering = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue("\(value), \(detail)")
    }
}

/// Rolling 7-day stacked activity bar strip. Static between snapshots and
/// midnight rollover — no minute-ticking view rebuilds.
private struct StatsSevenDayCard: View {
    let days: [TodayActivityDay]
    let activeDaysLast7: Int
    let showsWriting: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoveredDayID: TimeInterval?

    private static let maxBarHeight: CGFloat = 68

    private var peakCaptures: Int {
        max(1, days.map(\.totalCaptures).max() ?? 1)
    }

    private var hoveredDay: TodayActivityDay? {
        hoveredDayID.flatMap { id in days.first { $0.id == id } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("LAST 7 DAYS")
                        .font(LibraryTokens.label)
                        .tracking(LibraryTokens.labelTracking)
                        .foregroundStyle(LibraryTokens.ink3)
                        .fixedSize()
                    if hoveredDay == nil {
                        Text("\(activeDaysLast7)/\(TodayStatsBuilder.activityDayCount) active")
                            .font(LibraryTokens.small)
                            .monospacedDigit()
                            .foregroundStyle(LibraryTokens.ink3)
                            .fixedSize()
                    }
                }
                Spacer(minLength: 8)
                if let day = hoveredDay {
                    dayHoverReadout(day)
                } else {
                    legend
                }
            }
            .frame(minHeight: 16)

            HStack(alignment: .bottom, spacing: 6) {
                ForEach(days) { day in
                    dayColumn(day)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .statsCardSurface()
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hoveredDayID)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.today.activity-7d")
    }

    private var legend: some View {
        HStack(spacing: 12) {
            legendDot("Meetings", color: LibraryTokens.meetingsStream)
            legendDot("Dictations", color: LibraryTokens.dictationStream)
            if showsWriting {
                legendDot("Writing", color: LibraryTokens.writingStream)
            }
        }
    }

    private func legendDot(_ title: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(title)
                .font(LibraryTokens.small)
                .foregroundStyle(LibraryTokens.ink2)
        }
    }

    private func dayHoverReadout(_ day: TodayActivityDay) -> some View {
        HStack(spacing: 10) {
            Text(TodayCopy.dayHoverTitle(day))
                .font(TextRole.small.font(weight: .medium))
                .foregroundStyle(LibraryTokens.ink)
            if day.isEmpty {
                Text("No captures")
                    .font(LibraryTokens.small)
                    .foregroundStyle(LibraryTokens.ink3)
            } else {
                if day.meetings > 0 {
                    let length = day.meetingMinutes > 0 ? " (\(TodayCopy.duration(minutes: day.meetingMinutes)))" : ""
                    readoutMetric(
                        TodayCopy.count(day.meetings, singular: "meeting", plural: "meetings") + length,
                        color: LibraryTokens.meetingsStream
                    )
                }
                if day.dictations > 0 {
                    let detail = day.dictationWords > 0
                        ? "\(TodayCopy.count(day.dictations, singular: "dictation", plural: "dictations")) \u{00B7} \(TodayCopy.words(day.dictationWords))"
                        : TodayCopy.count(day.dictations, singular: "dictation", plural: "dictations")
                    readoutMetric(detail, color: LibraryTokens.dictationStream)
                }
                if day.writingEntries > 0 {
                    let detail = day.writingWords > 0
                        ? "\(TodayCopy.words(day.writingWords)) written"
                        : TodayCopy.count(day.writingEntries, singular: "entry", plural: "entries")
                    readoutMetric(detail, color: LibraryTokens.writingStream)
                }
            }
        }
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.85)
    }

    private func readoutMetric(_ text: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text)
                .font(LibraryTokens.small)
                .foregroundStyle(LibraryTokens.ink2)
        }
    }

    private func dayColumn(_ day: TodayActivityDay) -> some View {
        let total = day.totalCaptures
        let isHovered = hoveredDayID == day.id
        let isDimmed = hoveredDayID != nil && !isHovered
        let scaledHeight = total > 0
            ? min(Self.maxBarHeight, max(8, Self.maxBarHeight * CGFloat(total) / CGFloat(peakCaptures)))
            : 4
        let tooltip = TodayCopy.dayActivityTooltip(day)
        let segmentSpacing: CGFloat = 1.5
        let activeSegments: [(id: String, count: Int, color: Color)] = [
            day.writingEntries > 0 ? ("writing", day.writingEntries, LibraryTokens.writingStream) : nil,
            day.dictations > 0 ? ("dictations", day.dictations, LibraryTokens.dictationStream) : nil,
            day.meetings > 0 ? ("meetings", day.meetings, LibraryTokens.meetingsStream) : nil,
        ].compactMap { $0 }
        let segmentHeights = TodayStatsBarLayout.segmentSizes(
            weights: activeSegments.map { Double($0.count) },
            totalSize: Double(scaledHeight),
            spacing: Double(segmentSpacing),
            minimumSegment: 3
        )

        return VStack(spacing: 6) {
            Text(total > 0 ? "\(total)" : " ")
                .font(TextRole.small.font(weight: isHovered ? .medium : .regular))
                .monospacedDigit()
                .foregroundStyle((isHovered || day.isToday) ? LibraryTokens.ink : LibraryTokens.ink3)

            ZStack(alignment: .bottom) {
                Color.clear
                    .frame(height: Self.maxBarHeight)
                if total == 0 {
                    Capsule()
                        .fill(LibraryTokens.hairline)
                        .frame(maxWidth: 26)
                        .frame(height: 3)
                } else {
                    VStack(spacing: segmentSpacing) {
                        ForEach(Array(activeSegments.enumerated()), id: \.element.id) { index, seg in
                            Rectangle()
                                .fill(seg.color)
                                .frame(height: CGFloat(segmentHeights[index]))
                        }
                    }
                    .frame(maxWidth: 26)
                    .frame(height: scaledHeight)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
            }

            VStack(spacing: 1) {
                Text(day.isToday ? "Today" : TodayCopy.weekdayShort(for: day.day))
                    .font(TextRole.small.font(weight: (isHovered || day.isToday) ? .semibold : .regular))
                    .foregroundStyle((isHovered || day.isToday) ? LibraryTokens.ink : LibraryTokens.ink2)
                Text(TodayCopy.dayNumber(for: day.day))
                    .font(.system(size: 10))
                    .monospacedDigit()
                    .foregroundStyle(isHovered ? LibraryTokens.ink2 : LibraryTokens.ink3)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isHovered ? DesignTokens.fill : Color.clear)
        )
        .opacity(isDimmed ? 0.5 : 1)
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                hoveredDayID = day.id
            } else if hoveredDayID == day.id {
                hoveredDayID = nil
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tooltip)
    }
}

private struct StatsStreakCard: View {
    private enum HoverTarget: Equatable {
        case hero
        case best
        case thirtyDays
        case allTime
    }

    let streak: TodayStreakSummary
    let activeToday: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoverTarget: HoverTarget?

    private var hoverDetailText: String? {
        switch hoverTarget {
        case .hero: return TodayCopy.streakStatusDetail(streak, activeToday: activeToday)
        case .best: return "Longest run"
        case .thirtyDays: return TodayCopy.thirtyDayActivityPercent(streak)
        case .allTime: return "Distinct active days"
        case nil: return nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("STREAK")
                    .font(LibraryTokens.label)
                    .tracking(LibraryTokens.labelTracking)
                    .foregroundStyle(LibraryTokens.ink3)
                    .fixedSize()
                Spacer(minLength: 8)
                if let detail = hoverDetailText {
                    Text(detail)
                        .font(LibraryTokens.small)
                        .monospacedDigit()
                        .foregroundStyle(LibraryTokens.ink2)
                        .lineLimit(1)
                        .transition(.opacity)
                }
            }
            .frame(minHeight: 16)

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(TodayFormatterCache.decimalString(streak.currentDays))
                    .font(.system(size: 26, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(LibraryTokens.ink)
                Text(streak.currentDays == 1 ? "day" : "days")
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink2)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .onHover { hovering in
                if hovering {
                    hoverTarget = .hero
                } else if hoverTarget == .hero {
                    hoverTarget = nil
                }
            }

            VStack(spacing: 2) {
                metricRow("Best", value: TodayCopy.count(streak.longestDays, singular: "day", plural: "days"), target: .best)
                metricRow("30 days", value: "\(streak.activeDaysLast30) / \(TodayStatsBuilder.rollingMonthDayCount)", target: .thirtyDays)
                metricRow("All time", value: TodayCopy.count(streak.totalActiveDays, singular: "day", plural: "days"), target: .allTime)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .statsCardSurface()
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hoverTarget)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.today.streak")
    }

    private func metricRow(_ label: String, value: String, target: HoverTarget) -> some View {
        let isHovered = hoverTarget == target
        return HStack {
            Text(label)
                .font(LibraryTokens.meta)
                .foregroundStyle(isHovered ? LibraryTokens.ink : LibraryTokens.ink2)
            Spacer(minLength: 12)
            Text(value)
                .font(TextRole.meta.font(weight: .medium))
                .monospacedDigit()
                .foregroundStyle(LibraryTokens.ink)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous)
                .fill(isHovered ? DesignTokens.fill : Color.clear)
        )
        .padding(.horizontal, -6)
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                hoverTarget = target
            } else if hoverTarget == target {
                hoverTarget = nil
            }
        }
    }
}

private struct StatsCaptureMixCard: View {
    let segments: [TodayCaptureMixSegment]
    let rangeTitle: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoveredKind: TodayRecentItem.Kind?

    private var hasCaptures: Bool {
        segments.contains { $0.count > 0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LibrarySectionLabel(text: "Capture mix", trailing: rangeTitle)

            GeometryReader { geo in
                let active = segments.filter { $0.count > 0 }
                let spacing: CGFloat = 2
                let widths = TodayStatsBarLayout.segmentSizes(
                    weights: active.map(\.share),
                    totalSize: Double(geo.size.width),
                    spacing: Double(spacing),
                    minimumSegment: 4
                )
                HStack(spacing: spacing) {
                    if active.isEmpty {
                        Capsule()
                            .fill(LibraryTokens.hairline)
                            .frame(maxWidth: .infinity)
                    } else {
                        ForEach(Array(active.enumerated()), id: \.element.id) { index, segment in
                            Rectangle()
                                .fill(segment.kind.streamColor)
                                .frame(width: CGFloat(widths[index]))
                                .opacity(hoveredKind == nil || hoveredKind == segment.kind ? 1 : 0.35)
                                .contentShape(Rectangle())
                                .onHover { hovering in
                                    if hovering {
                                        hoveredKind = segment.kind
                                    } else if hoveredKind == segment.kind {
                                        hoveredKind = nil
                                    }
                                }
                        }
                    }
                }
                .frame(width: geo.size.width, alignment: .leading)
                .clipShape(Capsule())
            }
            .frame(height: 8)

            VStack(spacing: 2) {
                ForEach(segments) { segment in
                    let isHovered = hoveredKind == segment.kind
                    let isDimmed = hoveredKind != nil && !isHovered
                    let percentText = hasCaptures ? "\(segment.percentage)%" : "0%"
                    HStack(spacing: 8) {
                        Circle()
                            .fill(segment.kind.streamColor)
                            .frame(width: 7, height: 7)
                        Text(segment.title)
                            .font(LibraryTokens.meta)
                            .foregroundStyle(LibraryTokens.ink)
                        Spacer(minLength: 8)
                        if isHovered {
                            Text(segment.detail)
                                .font(LibraryTokens.small)
                                .foregroundStyle(LibraryTokens.ink2)
                                .monospacedDigit()
                                .lineLimit(1)
                                .transition(.opacity)
                        }
                        Text(percentText)
                            .font(TextRole.meta.font(weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(isHovered ? LibraryTokens.ink : LibraryTokens.ink2)
                            .frame(width: 34, alignment: .trailing)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous)
                            .fill(isHovered ? DesignTokens.fill : Color.clear)
                    )
                    .padding(.horizontal, -6)
                    .opacity(isDimmed ? 0.55 : 1)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        if hovering {
                            hoveredKind = segment.kind
                        } else if hoveredKind == segment.kind {
                            hoveredKind = nil
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(segment.title), \(percentText), \(segment.detail)")
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .statsCardSurface()
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hoveredKind)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.today.capture-mix")
    }
}
