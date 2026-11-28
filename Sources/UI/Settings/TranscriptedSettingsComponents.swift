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
        case .neutral:
            return Color.primary.opacity(0.04)
        case .accent:
            return LibraryTokens.ink.opacity(0.13)
        case .warning:
            return LibraryTokens.attention.opacity(0.12)
        case .destructive:
            return DesignTokens.danger.opacity(0.10)
        }
    }

    static func pressedFill(for tone: SettingsInteractionTone) -> Color {
        switch tone {
        case .neutral:
            return Color.primary.opacity(0.07)
        case .accent:
            return LibraryTokens.ink.opacity(0.18)
        case .warning:
            return LibraryTokens.attention.opacity(0.17)
        case .destructive:
            return DesignTokens.danger.opacity(0.15)
        }
    }

    static func hoverStroke(for tone: SettingsInteractionTone) -> Color {
        switch tone {
        case .neutral:
            return Color.primary.opacity(0.10)
        case .accent:
            return LibraryTokens.ink.opacity(0.30)
        case .warning:
            return LibraryTokens.attention.opacity(0.26)
        case .destructive:
            return DesignTokens.danger.opacity(0.22)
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
                .background(shape.fill(fillColor))
                .overlay(shape.stroke(strokeColor, lineWidth: lineWidth))
                .contentShape(shape)
                .opacity(isEnabled ? 1 : 0.55)
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
                .onHover { isHovering = $0 }
                .animation(SettingsInteractionPalette.animation, value: isHovering)
                .animation(SettingsInteractionPalette.pressAnimation, value: configuration.isPressed)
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
                .font(.caption.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                // Optically even: the symbol side reads heavier, so it gets less.
                .padding(.leading, 8)
                .padding(.trailing, 10)
                .padding(.vertical, 6)
            } else {
                // Tabular digits, so counts like "Choose apps (12)" don't jitter.
                Text(title)
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
            }
        }
        .buttonStyle(SettingsHoverButtonStyle(
            tone: tone,
            normalFill: normalFill,
            normalStroke: normalStroke
        ))
        .frame(minHeight: LibraryTokens.minimumHitTarget)
        .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous))
        .settingsAutomationIdentifier(automationIdentifier)
    }

    private var normalFill: Color {
        switch tone {
        case .neutral:
            return Color.primary.opacity(0.025)
        case .accent:
            return LibraryTokens.ink.opacity(0.08)
        case .warning:
            return LibraryTokens.attention.opacity(0.08)
        case .destructive:
            return DesignTokens.danger.opacity(0.06)
        }
    }

    private var normalStroke: Color {
        switch tone {
        case .neutral:
            return Color.primary.opacity(0.06)
        case .accent:
            return LibraryTokens.ink.opacity(0.16)
        case .warning:
            return LibraryTokens.attention.opacity(0.16)
        case .destructive:
            return DesignTokens.danger.opacity(0.14)
        }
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
                    .font(.headline)

                Spacer()

                Text(status)
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(tintColor)
                    .frame(
                        minWidth: progress == nil ? 0 : 104, // Reserve a stable slot while progress changes.
                        alignment: .trailing
                    )
            }

            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let progress {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .accessibilityLabel(Text(status))
            }

            if let actionTitle, let action {
                Button {
                    action()
                } label: {
                    Text(actionTitle)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
                .buttonStyle(SettingsHoverButtonStyle(
                    tone: statusActionTone,
                    normalFill: Color.primary.opacity(0.025),
                    normalStroke: Color.primary.opacity(0.06)
                ))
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

    private var statusActionTone: SettingsInteractionTone {
        switch tone {
        case .ready:
            return .neutral
        case .working:
            return .accent
        case .caution:
            return .warning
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
    let action: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? LibraryTokens.ink2 : LibraryTokens.attention)
                .font(.system(size: 16, weight: .semibold))
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                Text(kind.title)
                    .font(.subheadline.weight(.semibold))
                Text(kind.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if kind == .systemAudioRecording {
                    if systemAudioStatusIsLive {
                        // macOS's own answer: no hedging needed.
                        if !granted {
                            Text("Off. Meetings record just your mic until you turn it on.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else if granted {
                        Text("Worked last time we checked.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Not checked yet. Play some audio in another app, then check again.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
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

            Button {
                action()
            } label: {
                Text(granted ? "Review" : kind.actionButtonTitle)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
            }
            .buttonStyle(SettingsHoverButtonStyle(
                tone: granted ? .neutral : .warning,
                normalFill: Color.primary.opacity(0.025),
                normalStroke: Color.primary.opacity(0.06)
            ))
            .accessibilityIdentifier("transcripted.settings.permissions.\(kind.rawValue).action")
        }
    }

    private var systemAudioMigrationDisclosure: some View {
        // Shown to anyone without a confirmed grant, most of whom never had
        // the old screen-and-audio permission, so it's framed as setup steps.
        DisclosureGroup("How to turn it on") {
            Text(TranscriptedPermissionKind.systemAudioRecordingMigrationInstructions)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
        .accessibilityIdentifier("transcripted.settings.permissions.systemAudioRecording.migration")
    }
}
