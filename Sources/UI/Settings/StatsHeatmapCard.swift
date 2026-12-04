import SwiftUI

/// The Stats page's year heatmap: 53 weeks of day squares in the stream's
/// color, quartile-shaded, drawn in one `Canvas` so 371 squares cost one
/// view. Squares snap to whole pixels and stretch to fill the card's width.
/// Hovering a square shows its date and count. On the first open of the app
/// run the columns fade in left to right; Reduce Motion skips it.
struct StatsHeatmapCard: View {
    let heatmap: StatsHeatmap
    let stream: StatsStream
    let playsIntro: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @State private var gridWidth: CGFloat = 0
    @State private var hovered: StatsHeatmapCoordinate?
    @State private var reveal: Double

    static let weekdayColumnWidth: CGFloat = 26

    init(heatmap: StatsHeatmap, stream: StatsStream, playsIntro: Bool) {
        self.heatmap = heatmap
        self.stream = stream
        self.playsIntro = playsIntro
        _reveal = State(initialValue: playsIntro ? 0 : 1)
    }

    private var layout: StatsHeatmapLayout {
        StatsHeatmapLayout(width: gridWidth, scale: displayScale)
    }

    private var activeCells: [StatsHeatmapCell] {
        heatmap.columns.flatMap { $0 }.compactMap { $0 }.filter { $0.count > 0 }
    }

    private var hoveredCell: StatsHeatmapCell? {
        hovered.flatMap { heatmap.cell(column: $0.column, row: $0.row) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("PAST YEAR")
                    .font(LibraryTokens.label)
                    .tracking(LibraryTokens.labelTracking)
                    .foregroundStyle(LibraryTokens.ink3)
                Spacer(minLength: 8)
                Text(StatsCopy.activeDays(heatmap.activeDays))
                    .font(LibraryTokens.small)
                    .monospacedDigit()
                    .foregroundStyle(LibraryTokens.ink3)
                    .contentTransition(.numericText())
            }
            .padding(.bottom, 12)

            HStack(alignment: .top, spacing: 0) {
                weekdayColumn
                VStack(alignment: .leading, spacing: 6) {
                    grid
                    monthRow
                }
            }

            HStack(spacing: 8) {
                Text("Today is outlined")
                Spacer(minLength: 8)
                legend
            }
            .font(.system(size: 10.5))
            .foregroundStyle(LibraryTokens.ink3)
            .padding(.top, 10)
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .statsCardSurface()
        .zIndex(hovered == nil ? 0 : 1)
        .onAppear(perform: playIntroIfNeeded)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Past year of \(stream.title.lowercased()), \(StatsCopy.activeDays(heatmap.activeDays))")
        .accessibilityIdentifier("transcripted.today.heatmap")
    }

    private func playIntroIfNeeded() {
        guard reveal < 1 else { return }
        if reduceMotion {
            reveal = 1
        } else {
            withAnimation(.easeOut(duration: 0.85)) { reveal = 1 }
        }
    }

    // MARK: Pieces

    private var grid: some View {
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: layout.height)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { gridWidth = $0 }
            .overlay(alignment: .topLeading) {
                StatsHeatmapCanvas(
                    heatmap: heatmap,
                    layout: layout,
                    color: stream.statsColor,
                    hovered: hovered,
                    reveal: reveal
                )
                .id(stream)
                .transition(.opacity)
            }
            .contentShape(Rectangle())
            // VoiceOver steps through the active days with the same readout
            // the pointer gets; the Canvas itself has no elements.
            .accessibilityElement(children: .ignore)
            .accessibilityChildren {
                ForEach(activeCells) { cell in
                    Rectangle().accessibilityLabel(StatsCopy.tooltip(cell, stream: stream))
                }
            }
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    let next = layout.coordinate(at: point).flatMap { heatmap.cell(column: $0.column, row: $0.row) == nil ? nil : $0 }
                    if next != hovered { hovered = next }
                case .ended:
                    hovered = nil
                }
            }
            .overlay(alignment: .topLeading) {
                if let hovered, let cell = hoveredCell {
                    tooltip(cell, at: hovered)
                }
            }
    }

    private func tooltip(_ cell: StatsHeatmapCell, at coordinate: StatsHeatmapCoordinate) -> some View {
        let rect = layout.rect(column: coordinate.column, row: coordinate.row)
        // Near an edge the pill hangs inward so it stays over the card.
        let edgeColumns = 6
        return StatsHoverPill(text: StatsCopy.tooltip(cell, stream: stream))
            .alignmentGuide(.top) { d in d[.bottom] - rect.minY + 6 }
            .alignmentGuide(.leading) { d in
                if coordinate.column < edgeColumns { return d[.leading] - rect.minX }
                if coordinate.column >= StatsHeatmap.weekCount - edgeColumns { return d[.trailing] - rect.maxX }
                return d[HorizontalAlignment.center] - rect.midX
            }
    }

    private var weekdayColumn: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(heatmap.weekdayLabels.enumerated()), id: \.offset) { row, label in
                if !label.isEmpty {
                    let rect = layout.rect(column: 0, row: row)
                    Text(label)
                        .font(.system(size: 9.5))
                        .foregroundStyle(LibraryTokens.ink3)
                        .lineLimit(1)
                        .fixedSize()
                        .frame(height: rect.height)
                        .offset(y: rect.minY)
                }
            }
        }
        .frame(width: Self.weekdayColumnWidth, height: layout.height, alignment: .topLeading)
        .accessibilityHidden(true)
    }

    private var monthRow: some View {
        ZStack(alignment: .topLeading) {
            ForEach(heatmap.monthLabels, id: \.column) { label in
                Text(label.title)
                    .font(.system(size: 10))
                    .foregroundStyle(LibraryTokens.ink3)
                    .fixedSize()
                    .offset(x: layout.rect(column: label.column, row: 0).minX)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 13, alignment: .topLeading)
        .accessibilityHidden(true)
    }

    private var legend: some View {
        HStack(spacing: 3) {
            Text("Less").padding(.trailing, 2)
            ForEach(0..<StatsHeatmap.levelCount, id: \.self) { level in
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(StatsHeatmapCanvas.fill(level: level, color: stream.statsColor))
                    .frame(width: 9, height: 9)
            }
            Text("More").padding(.leading, 2)
        }
    }
}

struct StatsHeatmapCoordinate: Equatable {
    let column: Int
    let row: Int
}

/// Square positions for a given width: equal steps that end exactly at the
/// right edge, each edge rounded to the display's pixel grid.
struct StatsHeatmapLayout: Equatable {
    static let gap: CGFloat = 3

    let width: CGFloat
    let scale: CGFloat

    private var step: CGFloat {
        max(0, (width + Self.gap) / CGFloat(StatsHeatmap.weekCount))
    }

    var height: CGFloat {
        guard width > 0 else { return 0 }
        return snap(7 * step - Self.gap)
    }

    func rect(column: Int, row: Int) -> CGRect {
        let cell = max(1, step - Self.gap)
        let minX = snap(CGFloat(column) * step)
        let minY = snap(CGFloat(row) * step)
        let maxX = snap(CGFloat(column) * step + cell)
        let maxY = snap(CGFloat(row) * step + cell)
        return CGRect(x: minX, y: minY, width: max(1, maxX - minX), height: max(1, maxY - minY))
    }

    func coordinate(at point: CGPoint) -> StatsHeatmapCoordinate? {
        guard step > 0, point.x >= 0, point.y >= 0 else { return nil }
        let column = Int(point.x / step)
        let row = Int(point.y / step)
        guard column < StatsHeatmap.weekCount, row < 7 else { return nil }
        return StatsHeatmapCoordinate(column: column, row: row)
    }

    private func snap(_ value: CGFloat) -> CGFloat {
        let scale = max(1, scale)
        return (value * scale).rounded() / scale
    }
}

/// One `Canvas` for every square. `reveal` animates 0 → 1 once for the
/// intro: each column fades and grows in a little after the one before.
private struct StatsHeatmapCanvas: View, Animatable {
    let heatmap: StatsHeatmap
    let layout: StatsHeatmapLayout
    let color: Color
    let hovered: StatsHeatmapCoordinate?
    var reveal: Double

    nonisolated var animatableData: Double {
        get { reveal }
        set { reveal = newValue }
    }

    /// Shades over the card: the stream color at rising strength.
    static func fill(level: Int, color: Color) -> Color {
        switch level {
        case 1: return color.opacity(0.26)
        case 2: return color.opacity(0.48)
        case 3: return color.opacity(0.72)
        case 4: return color
        default: return DesignTokens.fill
        }
    }

    private func columnProgress(_ column: Int) -> Double {
        guard reveal < 1 else { return 1 }
        let spread = 0.35
        let start = (1 - spread) * Double(column) / Double(max(1, StatsHeatmap.weekCount - 1))
        return min(1, max(0, (reveal - start) / spread))
    }

    var body: some View {
        Canvas { context, _ in
            for (column, days) in heatmap.columns.enumerated() {
                let progress = columnProgress(column)
                guard progress > 0 else { continue }
                for (row, cell) in days.enumerated() {
                    guard let cell else { continue }
                    var rect = layout.rect(column: column, row: row)
                    if progress < 1 {
                        let shrink = rect.width * 0.2 * (1 - progress)
                        rect = rect.insetBy(dx: shrink, dy: shrink)
                    }
                    let radius = min(2.5, rect.width * 0.28)
                    let shape = Path(roundedRect: rect, cornerRadius: radius, style: .continuous)
                    var square = context
                    square.opacity = progress
                    square.fill(shape, with: .color(Self.fill(level: cell.level, color: color)))
                    let isHovered = hovered == StatsHeatmapCoordinate(column: column, row: row)
                    if cell.isToday || isHovered {
                        let ring = Path(
                            roundedRect: rect.insetBy(dx: -1.5, dy: -1.5),
                            cornerRadius: radius + 1.5,
                            style: .continuous
                        )
                        square.stroke(ring, with: .color(isHovered ? LibraryTokens.ink : LibraryTokens.ink3), lineWidth: 1)
                    }
                }
            }
        }
        .frame(width: layout.width, height: layout.height)
        .allowsHitTesting(false)
    }
}

extension StatsStream {
    var statsColor: Color {
        switch self {
        case .dictation: return LibraryTokens.dictationStream
        case .meetings: return LibraryTokens.meetingsStream
        }
    }
}

/// Floating matte hover pill, matching the scrub-rail and VoicePrint tooltips.
struct StatsHoverPill: View {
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

extension View {
    /// The library card (Meetings and Dictations): the card fill and a
    /// whisper of shadow on light windows for depth.
    func statsCardSurface() -> some View {
        background(
            RoundedRectangle(cornerRadius: LibraryTokens.radiusRaised, style: .continuous)
                .fill(HomeMeetingCardSurface.fill)
                .shadow(color: HomeMeetingCardSurface.shadow, radius: 1, y: 1)
        )
    }
}
