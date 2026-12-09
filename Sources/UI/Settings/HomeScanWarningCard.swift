import SwiftUI

struct HomeScanWarningCard: View {
    let model: HomeScanWarningCardModel
    let onRetry: () -> Void
    let onReveal: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(DesignTokens.IconSize.large.font(weight: .semibold))
                    .foregroundStyle(LibraryTokens.attention)
                    .frame(width: 34, height: 34)
                    .background(LibraryTokens.attention.opacity(0.12), in: RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous))

                VStack(alignment: .leading, spacing: 4) {
                    Text(model.title)
                        .textRole(.heading)
                        .foregroundStyle(LibraryTokens.ink)
                    Text(model.detail)
                        .font(LibraryTokens.meta)
                        .foregroundStyle(LibraryTokens.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 12)

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(DesignTokens.IconSize.chevron.font(weight: .bold))
                        .foregroundStyle(LibraryTokens.ink3)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Dismiss")
                .accessibilityLabel("Dismiss")
                .accessibilityIdentifier("transcripted.home.scan-warning.dismiss")
            }

            HStack(spacing: 8) {
                Button(action: onRetry) {
                    Text(model.retryTitle)
                }
                .buttonStyle(.transcriptedPrimary)
                .controlSize(.small)
                .accessibilityIdentifier("transcripted.home.scan-warning.retry")

                Button(action: onReveal) {
                    Text(model.revealTitle)
                }
                .buttonStyle(.transcriptedSecondary)
                .controlSize(.small)
                .accessibilityIdentifier("transcripted.home.scan-warning.reveal")
            }
        }
        // The library card (the Meetings cards' fill, radius and padding),
        // with an amber edge for the warning state.
        .padding(HomeMeetingRowLayout.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: LibraryTokens.radiusRaised, style: .continuous)
                .fill(HomeMeetingCardSurface.fill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: LibraryTokens.radiusRaised, style: .continuous)
                .strokeBorder(LibraryTokens.attention.opacity(0.28), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.home.scan-warning")
    }
}
