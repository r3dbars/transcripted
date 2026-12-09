import AppKit
import SwiftUI

/// Wraps a `@State` mirror binding so writing a new value also fires settings
/// telemetry, persists it, and optionally runs a further side effect, in that
/// fixed order: mirror -> track -> persist -> sideEffect. This fixed order is
/// only safe when `track` and `persist` are independent of each other — i.e.
/// telemetry doesn't read back whatever `persist` just wrote. That does NOT
/// hold for every settings toggle: `AnalyticsReporter.trackEvent` drops any
/// event fired while `AnalyticsPreferences` reads disabled, so the anonymous-
/// analytics toggle's own transition event needs `persist` before `track` on
/// enable (and the reverse on disable) — that site is intentionally left as a
/// hand-written `Binding(get:set:)` rather than routed through this helper.
///
/// Centralizes the "read local mirror -> track telemetry -> persist to
/// preferences" triple that `TranscriptedSettingsView` otherwise hand-writes
/// at each settings toggle/picker site. Sites with branching, multi-step, or
/// order-dependent side effects beyond a single trailing closure are left as
/// hand-written `Binding(get:set:)` blocks rather than forced through this
/// helper.
@MainActor
func persistedSettingsBinding<Value>(
    _ state: Binding<Value>,
    persist: @escaping (Value) -> Void,
    track: ((Value) -> Void)? = nil,
    sideEffect: ((Value) -> Void)? = nil
) -> Binding<Value> {
    Binding(
        get: { state.wrappedValue },
        set: { newValue in
            state.wrappedValue = newValue
            track?(newValue)
            persist(newValue)
            sideEffect?(newValue)
        }
    )
}

struct SettingsPageIntro: View {
    let title: String
    var summary: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: summaryText == nil ? 0 : 8) {
            Text(title)
                .font(LibraryTokens.title)

            if let summaryText {
                Text(summaryText)
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var summaryText: String? {
        guard let summary else { return nil }
        let trimmedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedSummary.isEmpty ? nil : summary
    }
}


enum SettingsInteractionTone {
    case neutral
    case accent
    case warning
    case destructive
}

enum SettingsInteractionPalette {
    static let animation = Animation.easeOut(duration: 0.12)
    static let pressAnimation = Animation.easeOut(duration: 0.1)

    static func hoverFill(for tone: SettingsInteractionTone) -> Color {
        switch tone {
        case .neutral, .destructive: return DesignTokens.fill
        case .accent: return DesignTokens.fillStrong
        case .warning: return LibraryTokens.attention.opacity(0.12)
        }
    }

    static func pressedFill(for tone: SettingsInteractionTone) -> Color {
        switch tone {
        case .neutral, .accent, .destructive: return DesignTokens.fillStrong
        case .warning: return LibraryTokens.attention.opacity(0.17)
        }
    }

    static func hoverStroke(for tone: SettingsInteractionTone) -> Color {
        switch tone {
        case .neutral, .destructive: return DesignTokens.hairline
        case .accent: return DesignTokens.hairlineStrong
        case .warning: return LibraryTokens.attention.opacity(0.26)
        }
    }
}

struct SettingsHoverButtonStyle: ButtonStyle {
    let tone: SettingsInteractionTone
    let cornerRadius: CGFloat
    let normalFill: Color
    let normalStroke: Color
    let hoverFill: Color?
    let pressedFill: Color?
    let hoverStroke: Color?
    let lineWidth: CGFloat

    init(
        tone: SettingsInteractionTone = .neutral,
        cornerRadius: CGFloat = DesignTokens.Radius.control,
        normalFill: Color = .clear,
        normalStroke: Color = .clear,
        hoverFill: Color? = nil,
        pressedFill: Color? = nil,
        hoverStroke: Color? = nil,
        lineWidth: CGFloat = 1
    ) {
        self.tone = tone
        self.cornerRadius = cornerRadius
        self.normalFill = normalFill
        self.normalStroke = normalStroke
        self.hoverFill = hoverFill
        self.pressedFill = pressedFill
        self.hoverStroke = hoverStroke
        self.lineWidth = lineWidth
    }

    func makeBody(configuration: Configuration) -> Body {
        Body(
            configuration: configuration,
            tone: tone,
            cornerRadius: cornerRadius,
            normalFill: normalFill,
            normalStroke: normalStroke,
            hoverFill: hoverFill,
            pressedFill: pressedFill,
            hoverStroke: hoverStroke,
            lineWidth: lineWidth
        )
    }

    struct Body: View {
        let configuration: Configuration
        let tone: SettingsInteractionTone
        let cornerRadius: CGFloat
        let normalFill: Color
        let normalStroke: Color
        let hoverFill: Color?
        let pressedFill: Color?
        let hoverStroke: Color?
        let lineWidth: CGFloat

        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var isHovering = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            configuration.label
                .frame(minHeight: LibraryTokens.minimumHitTarget)
                .background(shape.fill(fillColor))
                .overlay(shape.strokeBorder(strokeColor, lineWidth: lineWidth))
                .contentShape(shape)
                .opacity(isEnabled ? 1 : 0.55)
                .onHover { isHovering = $0 }
                .animation(reduceMotion ? nil : SettingsInteractionPalette.animation, value: isHovering)
                .animation(reduceMotion ? nil : SettingsInteractionPalette.pressAnimation, value: configuration.isPressed)
        }

        private var fillColor: Color {
            guard isEnabled else { return normalFill.opacity(0.65) }
            if configuration.isPressed {
                return pressedFill ?? SettingsInteractionPalette.pressedFill(for: tone)
            }
            if isHovering {
                return hoverFill ?? SettingsInteractionPalette.hoverFill(for: tone)
            }
            return normalFill
        }

        private var strokeColor: Color {
            guard isEnabled else { return normalStroke.opacity(0.5) }
            if configuration.isPressed || isHovering {
                return hoverStroke ?? SettingsInteractionPalette.hoverStroke(for: tone)
            }
            return normalStroke
        }
    }
}



struct SettingsInlineActionButton: View {
    let title: String
    var symbolName: String? = nil
    var tone: SettingsInteractionTone = .neutral
    var automationIdentifier: String? = nil
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            if let symbolName {
                Label {
                    Text(title)
                } icon: {
                    // Copy → check and the like swap in place, not with a jump.
                    Image(systemName: symbolName)
                        .contentTransition(.symbolEffect(.replace))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: symbolName)
                }
                .labelStyle(.titleAndIcon)
                .monospacedDigit()
            } else {
                // Tabular digits keep counts like "Choose apps (12)" steady.
                Text(title)
                    .monospacedDigit()
            }
        }
        .buttonStyle(TranscriptedButtonStyle(
            kind: tone == .destructive ? .quiet : .secondary,
            minimumHeight: LibraryTokens.minimumHitTarget
        ))
        .controlSize(.small)
        .settingsAutomationIdentifier(automationIdentifier)
    }
}

private extension View {
    @ViewBuilder
    func settingsAutomationIdentifier(_ identifier: String?) -> some View {
        if let identifier {
            accessibilityIdentifier(identifier)
        } else {
            self
        }
    }
}

struct SettingsStatusCard: View {
    enum Tone {
        case ready
        case working
        case caution
    }

    let title: String
    let status: String
    let detail: String
    let tone: Tone
    var progress: Double? = nil
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Circle()
                    .fill(tintColor)
                    .frame(width: 10, height: 10)

                Text(title)
                    .textRole(.heading)
                    .foregroundStyle(LibraryTokens.ink)

                Spacer()

                Text(status)
                    .textRole(.meta, weight: .semibold)
                    .monospacedDigit()
                    .foregroundStyle(tintColor)
                    .frame(
                        minWidth: progress == nil ? 0 : 104, // Reserve a stable slot while progress changes.
                        alignment: .trailing
                    )
            }

            Text(detail)
                .textRole(.small)
                .foregroundStyle(LibraryTokens.ink2)
                .fixedSize(horizontal: false, vertical: true)

            if let progress {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .accessibilityLabel(Text(status))
            }

            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.transcriptedSecondary)
                    .controlSize(.small)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.surface, style: .continuous)
                .fill(DesignTokens.fill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.surface, style: .continuous)
                .stroke(tintColor.opacity(0.16), lineWidth: 1)
        )
    }

    private var tintColor: Color {
        switch tone {
        case .ready:
            return LibraryTokens.ink2
        case .working:
            // Live progress is the one place green belongs here.
            return LibraryTokens.accent
        case .caution:
            return LibraryTokens.attention
        }
    }
}


struct PermissionSnapshot {
    private(set) var values: [TranscriptedPermissionKind: Bool]
    /// True when the System Audio Recording value came from macOS itself,
    /// not the app's cached history.
    private(set) var systemAudioStatusIsLive = false
    /// Cached Calendar denied/restricted/write-only status so SwiftUI redraws
    /// never call `EKEventStore.authorizationStatus` synchronously.
    private(set) var calendarAccessBlocked = false

    subscript(kind: TranscriptedPermissionKind) -> Bool? {
        values[kind]
    }

    static func current() -> PermissionSnapshot {
        let systemStatus = TranscriptedPermissionAccess.refreshSystemAudioRecordingStatusFromSystem()
        let values = Dictionary(uniqueKeysWithValues: TranscriptedPermissionKind.allCases.map {
            ($0, TranscriptedPermissionAccess.isGranted($0))
        })
        let calendarGranted = values[.calendar] ?? false
        return PermissionSnapshot(
            values: values,
            systemAudioStatusIsLive: systemStatus != .unavailable,
            calendarAccessBlocked: calendarGranted ? false : TranscriptedPermissionAccess.calendarAccessBlocked()
        )
    }
}

struct PermissionStatusRow: View {
    let kind: TranscriptedPermissionKind
    let granted: Bool
    var systemAudioStatusIsLive = false
    /// From `PermissionSnapshot`, so the calendar title doesn't ask EventKit on every redraw.
    var calendarAccessBlocked = false
    let action: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? LibraryTokens.ink2 : LibraryTokens.attention)
                .font(.system(size: 16, weight: .semibold))
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                Text(kind.title)
                    .textRole(.body, weight: .semibold)
                    .foregroundStyle(LibraryTokens.ink)
                Text(kind.summary)
                    .textRole(.small)
                    .foregroundStyle(LibraryTokens.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                if kind == .systemAudioRecording {
                    if systemAudioStatusIsLive {
                        // macOS's own answer: no hedging needed.
                        if !granted {
                            Text("Off. Meetings record just your mic until you turn it on.")
                                .textRole(.small)
                                .foregroundStyle(LibraryTokens.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else if granted {
                        Text("Worked last time we checked.")
                            .textRole(.small)
                            .foregroundStyle(LibraryTokens.ink2)
                    } else {
                        Text("Not checked yet. Play some audio in another app, then check again.")
                            .textRole(.small)
                            .foregroundStyle(LibraryTokens.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    // Only people still on the old screen-and-audio grant
                    // need the move to audio-only.
                    if !(systemAudioStatusIsLive && granted) {
                        systemAudioMigrationDisclosure
                    }
                }
            }

            Spacer()

            Button(actionTitle, action: action)
                .buttonStyle(.transcriptedSecondary)
                .controlSize(.small)
                .accessibilityIdentifier("transcripted.settings.permissions.\(kind.rawValue).action")
        }
    }

    private var actionTitle: String {
        if granted { return "Review" }
        if kind == .calendar {
            return TranscriptedPermissionKind.calendarActionTitle(accessBlocked: calendarAccessBlocked)
        }
        return kind.actionButtonTitle
    }

    private var systemAudioMigrationDisclosure: some View {
        // Shown to anyone without a confirmed grant, most of whom never had
        // the old screen-and-audio permission, so it's framed as setup steps.
        DisclosureGroup("How to turn it on") {
            Text(TranscriptedPermissionKind.systemAudioRecordingMigrationInstructions)
                .textRole(.small)
                .foregroundStyle(LibraryTokens.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .textRole(.small)
        .accessibilityIdentifier("transcripted.settings.permissions.systemAudioRecording.migration")
    }
}
