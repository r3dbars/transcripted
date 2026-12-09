import AppKit
import SwiftUI

/// The one source for Transcripted's look ("quiet paper, live green").
///
/// Every surface reads from here: the main window and onboarding through
/// `LibraryTokens`, the menu bar popover through `MenuTokens`, the notch island
/// through `NotchIslandPalette`. Colors come in AppKit (`DesignTokens.NS`) and
/// SwiftUI (`DesignTokens.*`) twins that resolve for light and dark.
///
/// Rules: primary buttons are ink, never a hue. Green (`live`) means live or
/// just-worked only: listening, recording, pasted, live progress. Never a
/// button, starred, copied, saved, "You" or today's date. Stream colors are
/// small marks, not fills. How to use it: `docs/ui-tokens.md`.
enum DesignTokens {
    // MARK: AppKit colors

    enum NS {
        /// Main content background (paper).
        static let paper = dynamic(dark: rgb(0x232325), light: rgb(0xF7F7F5))
        /// The darker sidebar tone next to the paper.
        static let paperSidebar = dynamic(dark: rgb(0x1A1A1B), light: rgb(0xEBEBE9))
        /// Primary text and primary-button fill.
        static let ink = dynamic(dark: rgb(0xF7F7F5), light: rgb(0x1A1A19))
        /// Secondary text: durations, counts, status lines.
        static let ink2 = inkAlpha(dark: 0.65, light: 0.68, highContrastDark: 0.82, highContrastLight: 0.84)
        /// Tertiary text: timestamps, hints, labels.
        static let ink3 = inkAlpha(dark: 0.54, light: 0.64, highContrastDark: 0.72, highContrastLight: 0.76)
        /// Dividers and quiet strokes.
        static let hairline = inkAlpha(dark: 0.12, light: 0.08, highContrastDark: 0.25, highContrastLight: 0.23)
        /// Secondary-button border; a hairline that still reads as a control.
        static let hairlineStrong = inkAlpha(dark: 0.30, light: 0.26, highContrastDark: 0.45, highContrastLight: 0.52)
        /// The one neutral fill: hover rows, raised cards, chips.
        static let fill = dynamic(dark: rgb(0xF7F7F5, alpha: 0.06), light: rgb(0x1A1A19, alpha: 0.045))
        /// Selected or pressed fill.
        static let fillStrong = dynamic(dark: rgb(0xF7F7F5, alpha: 0.12), light: rgb(0x1A1A19, alpha: 0.09))

        /// The root `.tint` for SwiftUI windows (switches, checkboxes, progress,
        /// focus): ink on light. On dark it steps down to a light grey so a
        /// switch's white knob still reads against its track.
        static let controlTint = dynamic(dark: rgb(0x9C9C99), light: rgb(0x1A1A19))

        /// Capture green. Live or just-worked only.
        static let live = dynamic(dark: liveOnDark, light: liveOnLight)
        /// Capture green on an always-dark surface (the island, the Writing card).
        static let liveOnDark = rgb(0x2EBD8C)
        /// Capture green on an always-light surface (an ink-filled button in
        /// dark mode, where the ink fill is light). The same value as `live`'s light side.
        static let liveOnLight = rgb(0x146A4D)
        /// Failed or needs-action states.
        static let attention = dynamic(dark: attentionOnDark, light: attentionOnLight)
        /// Attention amber on an always-dark surface (the island).
        static let attentionOnDark = rgb(0xE0A33E)
        /// Attention amber on an always-light surface. The same value as
        /// `attention`'s light side.
        static let attentionOnLight = rgb(0x885B0D)
        /// The truly destructive confirm, and nothing else. Recording is
        /// live, so its dot is `live` green.
        static let danger = NSColor.systemRed

        /// Stream marks: one hue per capture stream.
        static let dictationStream = dynamic(dark: rgb(0x7ABBA5), light: rgb(0x2F5D50))
        static let meetingsStream = dynamic(dark: rgb(0xB396DA), light: rgb(0x6B4C8A))
        static let writingStream = dynamic(dark: rgb(0xE0A86A), light: rgb(0x9E5F1E))

        private static func inkAlpha(
            dark: CGFloat,
            light: CGFloat,
            highContrastDark: CGFloat,
            highContrastLight: CGFloat
        ) -> NSColor {
            dynamic(
                dark: rgb(0xF7F7F5, alpha: dark),
                light: rgb(0x1A1A19, alpha: light),
                highContrastDark: rgb(0xF7F7F5, alpha: highContrastDark),
                highContrastLight: rgb(0x1A1A19, alpha: highContrastLight)
            )
        }
    }

    // MARK: SwiftUI colors

    static let paper = Color(nsColor: NS.paper)
    static let paperSidebar = Color(nsColor: NS.paperSidebar)
    static let ink = Color(nsColor: NS.ink)
    static let ink2 = Color(nsColor: NS.ink2)
    static let ink3 = Color(nsColor: NS.ink3)
    static let hairline = Color(nsColor: NS.hairline)
    static let hairlineStrong = Color(nsColor: NS.hairlineStrong)
    static let fill = Color(nsColor: NS.fill)
    static let fillStrong = Color(nsColor: NS.fillStrong)
    static let controlTint = Color(nsColor: NS.controlTint)
    static let live = Color(nsColor: NS.live)
    static let attention = Color(nsColor: NS.attention)
    static let danger = Color(nsColor: NS.danger)
    static let dictationStream = Color(nsColor: NS.dictationStream)
    static let meetingsStream = Color(nsColor: NS.meetingsStream)
    static let writingStream = Color(nsColor: NS.writingStream)

    // MARK: Shape

    enum Radius {
        /// Buttons, rows, chips, inputs, popover cards.
        static let control: CGFloat = 6
        /// Cards, toasts, lists.
        static let surface: CGFloat = 12
        /// Capsules: half the height.
        static func pill(height: CGFloat) -> CGFloat { height / 2 }
    }

    static let minimumHitTarget: CGFloat = 40

    // MARK: Helpers

    private static let highContrastOverrideLock = NSLock()
    nonisolated(unsafe) private static var highContrastOverride: Bool?

    static func withHighContrastOverride<T>(_ value: Bool?, perform body: () -> T) -> T {
        highContrastOverrideLock.lock()
        let previous = highContrastOverride
        highContrastOverride = value
        highContrastOverrideLock.unlock()
        defer {
            highContrastOverrideLock.lock()
            highContrastOverride = previous
            highContrastOverrideLock.unlock()
        }
        return body()
    }

    private static func isIncreaseContrastEnabled() -> Bool {
        highContrastOverrideLock.lock()
        let override = highContrastOverride
        highContrastOverrideLock.unlock()
        return override ?? NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }

    static func dynamic(
        dark: NSColor,
        light: NSColor,
        highContrastDark: NSColor? = nil,
        highContrastLight: NSColor? = nil
    ) -> NSColor {
        NSColor(name: nil) { appearance in
            let increaseContrast = isIncreaseContrastEnabled()
            switch appearance.bestMatch(from: [
                .accessibilityHighContrastDarkAqua, .accessibilityHighContrastAqua, .darkAqua, .aqua
            ]) {
            case .accessibilityHighContrastDarkAqua:
                return highContrastDark ?? dark
            case .accessibilityHighContrastAqua:
                return highContrastLight ?? light
            case .darkAqua:
                return increaseContrast ? (highContrastDark ?? dark) : dark
            default:
                return increaseContrast ? (highContrastLight ?? light) : light
            }
        }
    }

    static func rgb(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }
}

// MARK: - Type roles

/// The six text roles. Use `.textRole(.heading)` in SwiftUI (it applies
/// size, weight, tracking and the label's uppercase) or `role.nsFont` in AppKit.
enum TextRole: CaseIterable, Sendable {
    /// Page titles. 28 semibold, the system font.
    case display
    /// Card and sheet headings. 15 semibold.
    case heading
    /// Reading text, row titles (add `.medium`), settings rows. 13.
    case body
    /// Durations, counts, subtitles. 12.
    case meta
    /// Footnotes, captions, chips. 11.
    case small
    /// Section labels ("TODAY", "TRANSCRIPT"). SF 11 semibold, uppercase,
    /// tracked.
    case label

    var size: CGFloat {
        switch self {
        case .display: return 28
        case .heading: return 15
        case .body: return 13
        case .meta: return 12
        case .small, .label: return 11
        }
    }

    var defaultWeight: NSFont.Weight {
        switch self {
        case .display, .heading, .label: return .semibold
        case .body, .meta, .small: return .regular
        }
    }

    /// Letter spacing in points.
    var tracking: CGFloat { self == .label ? 0.5 : 0 }

    var isUppercased: Bool { self == .label }

    /// The AppKit font for this role, defaulting to the role's size and weight.
    func nsFont(weight: NSFont.Weight? = nil, size overrideSize: CGFloat? = nil) -> NSFont {
        let size = overrideSize ?? self.size
        return NSFont.systemFont(ofSize: size, weight: weight ?? defaultWeight)
    }

    /// The SwiftUI font (no tracking or case; use `.textRole(_:)` for those).
    func font(weight: Font.Weight? = nil) -> Font {
        .system(size: size, weight: weight ?? Self.swiftUIWeight(defaultWeight))
    }

    private static func swiftUIWeight(_ weight: NSFont.Weight) -> Font.Weight {
        switch weight {
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        default: return .regular
        }
    }
}

/// SF Symbol sizes. Icons are glyphs, not text, so they stay out of `TextRole`;
/// this is the small set a screen picks from instead of a one-off point size.
/// Use `Image(systemName:).font(IconSize.chevron.font(weight: .semibold))`.
extension DesignTokens {
    enum IconSize: CaseIterable, Sendable {
        /// Disclosure chevrons and tiny dismiss marks. 9.
        case chevron
        /// Inline glyphs beside small text: search, check, clear. 11.
        case glyph
        /// Icon buttons and info marks. 12.
        case control
        /// Transport controls and alert glyphs. 14.
        case large

        var points: CGFloat {
            switch self {
            case .chevron: return 9
            case .glyph: return 11
            case .control: return 12
            case .large: return 14
            }
        }

        func font(weight: Font.Weight = .regular) -> Font {
            .system(size: points, weight: weight)
        }
    }

    /// Always-dark card surface for review cards that sit on the paper
    /// background but must look like the black island (the Speakers "Who
    /// spoke?" cards). Near-black, a touch cooler than `NotchIslandPalette`'s
    /// pure black so the card edge still reads on a dark window.
    static let darkCardSurface = Color(red: 0.043, green: 0.043, blue: 0.047)
    /// Edge of `darkCardSurface`: the same hue, one step lighter.
    static let darkCardEdge = Color(red: 0.07, green: 0.07, blue: 0.075)

    /// Stats heatmap axis labels. Smaller than any `TextRole` on purpose: the
    /// weekday gutter is a fixed 26 pt and the month row a 13 pt minimum, so
    /// localized short names have to fit at these sizes.
    enum HeatmapAxis {
        /// "Mon", "Wed", "Fri" beside the grid. 9.5.
        static let weekday = Font.system(size: 9.5)
        /// "Jan", "Feb" above the grid. 10.
        static let month = Font.system(size: 10)
    }
}

extension View {
    /// Applies a text role: font, plus tracking and uppercase for `.label`.
    ///
    /// Roles with no tracking or case set only the font. Tracking and text
    /// case flow through the environment, where the modifier nearest the
    /// text wins, so a neutral `.tracking(0)` here would silently override a
    /// caller's own `.tracking(-0.2)` chained after it.
    @ViewBuilder
    func textRole(_ role: TextRole, weight: Font.Weight? = nil) -> some View {
        if role.tracking != 0 || role.isUppercased {
            self
                .font(role.font(weight: weight))
                .tracking(role.tracking)
                .textCase(role.isUppercased ? .uppercase : nil)
        } else {
            self.font(role.font(weight: weight))
        }
    }
}

extension View {
    /// The window-root tint: switches, checkboxes, progress and focus in ink
    /// instead of the Mac's accent color. Apply once at each SwiftUI root.
    func transcriptedRootTint() -> some View {
        tint(DesignTokens.controlTint)
    }
}
