import SwiftUI

/// The one empty state: a neutral icon tile, a title, one plain sentence, one
/// primary button, an optional secondary, and an optional line that teaches a
/// key. Meetings, Dictations and Speakers all draw it, so a page with nothing
/// on it looks the same everywhere.
///
/// The tile is the neutral fill. Stream colors (meetings purple, dictation
/// green) are deferred by the owner; don't tint it.
struct EmptyState: View {
    /// A button on the empty state. `automationIdentifier` stays the page's
    /// own id (UI smokes press it).
    struct Action {
        let title: String
        let automationIdentifier: String
        let perform: () -> Void
    }

    let symbolName: String
    let title: String
    let message: String
    /// Nil when the person can't act from here (Speakers without a way to
    /// start a meeting).
    var primary: Action?
    var secondary: Action?
    var keyHint: TodayKeyHint?
    var keyHintAutomationIdentifier = "transcripted.home.meetings.empty.key-hint"

    private static let tileSize: CGFloat = 44

    var body: some View {
        VStack(spacing: 12) {
            tile

            VStack(spacing: 4) {
                Text(title)
                    .textRole(.body, weight: .semibold)
                    .foregroundStyle(DesignTokens.ink)
                    .multilineTextAlignment(.center)

                Text(message)
                    .textRole(.meta)
                    .foregroundStyle(DesignTokens.ink2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 360)
            }

            if primary != nil || secondary != nil {
                HStack(spacing: 8) {
                    if let primary {
                        Button(primary.title, action: primary.perform)
                            .buttonStyle(.transcriptedPrimary)
                            .controlSize(.large)
                            .accessibilityIdentifier(primary.automationIdentifier)
                    }
                    if let secondary {
                        Button(secondary.title, action: secondary.perform)
                            .buttonStyle(.transcriptedSecondary)
                            .controlSize(.large)
                            .accessibilityIdentifier(secondary.automationIdentifier)
                    }
                }
                .padding(.top, 2)
            }

            if let keyHint {
                TodayKeyHintLine(
                    hint: keyHint,
                    style: .compact,
                    automationIdentifier: keyHintAutomationIdentifier
                )
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
        .padding(.horizontal, 16)
    }

    private var tile: some View {
        Image(systemName: symbolName)
            .textRole(.heading, weight: .regular)
            .imageScale(.large)
            .foregroundStyle(DesignTokens.ink2)
            .frame(width: Self.tileSize, height: Self.tileSize)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.surface, style: .continuous)
                    .fill(DesignTokens.fill)
            )
            .accessibilityHidden(true)
    }
}
