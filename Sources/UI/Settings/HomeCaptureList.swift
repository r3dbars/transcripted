import SwiftUI

struct HomeListEmptyState {
    let symbolName: String
    let title: String
    let message: String
    let actionTitle: String
    let automationIdentifier: String
    let action: () -> Void
    var secondaryActionTitle: String? = nil
    var secondaryAutomationIdentifier: String? = nil
    var secondaryAction: (() -> Void)? = nil
    var keyHint: TodayKeyHint? = nil
    var keyHintAutomationIdentifier: String = "transcripted.home.meetings.empty.key-hint"
}

private struct HomeEmptyStateView: View {
    let state: HomeListEmptyState

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: state.symbolName)
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.tertiary)

            VStack(spacing: 5) {
                Text(state.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.primary)

                Text(state.message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 360)
            }

            HStack(spacing: 8) {
                Button(action: state.action) {
                    Text(state.actionTitle)
                }
                .buttonStyle(.transcriptedPrimary)
                .controlSize(.large)
                .accessibilityIdentifier(state.automationIdentifier)

                if let secondaryTitle = state.secondaryActionTitle,
                   let secondaryAutomationIdentifier = state.secondaryAutomationIdentifier,
                   let secondaryAction = state.secondaryAction {
                    Button(action: secondaryAction) {
                        Text(secondaryTitle)
                    }
                    .buttonStyle(.transcriptedSecondary)
                    .controlSize(.large)
                    .accessibilityIdentifier(secondaryAutomationIdentifier)
                }
            }
            .padding(.top, 2)

            if let keyHint = state.keyHint {
                TodayKeyHintLine(
                    hint: keyHint,
                    style: .compact,
                    automationIdentifier: state.keyHintAutomationIdentifier
                )
                .padding(.top, 8)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, state.keyHint == nil ? 40 : 28)
        .padding(.horizontal, 16)
    }
}

// MARK: - Day-grouped list

/// Cached header formatter; `HomeDayGroupedList` is generic, so the static
/// storage lives here.
private enum HomeDayGroupedListFormatting {
    static let headerFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEEE, MMMM d"
        return formatter
    }()
}

/// How a day header reads. Dictations keep the ruled header; Meetings use
/// the quiet section label with no rule ("TODAY", "MONDAY, NOV 16").
enum HomeDayHeaderStyle {
    case ruled
    case label
}

struct HomeDayGroupedList<Item, Row: View>: View {
    let sections: [HomeDaySection<Item>]
    let emptyMessage: String
    var emptyState: HomeListEmptyState? = nil
    let getID: (Item) -> AnyHashable
    var sectionSpacing: CGFloat = 12
    var headerSpacing: CGFloat = 2
    /// Hairline dividers between rows. Off for lists of cards (Dictations),
    /// which carry their own edges.
    var showsRowDividers = true
    var headerStyle: HomeDayHeaderStyle = .ruled
    @ViewBuilder let row: (Item) -> Row

    private static var headerFormatter: DateFormatter {
        HomeDayGroupedListFormatting.headerFormatter
    }

    /// Plain-words day header: "Today", "Yesterday", or "Monday, August 3" —
    /// nothing the reader has to decode.
    static func headerTitle(for section: HomeDaySection<Item>) -> String {
        if section.label == "Today" || section.label == "Yesterday" {
            return section.label
        }
        return headerFormatter.string(from: section.day)
    }

    var body: some View {
        if sections.isEmpty {
            if let emptyState {
                HomeEmptyStateView(state: emptyState)
            } else {
                HStack {
                    Text(emptyMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.vertical, 28)
                .padding(.horizontal, 4)
            }
        } else {
            // The paged Settings scroll shell lays day sections out eagerly.
            VStack(alignment: .leading, spacing: sectionSpacing) {
                ForEach(sections) { section in
                    VStack(alignment: .leading, spacing: headerSpacing) {
                        switch headerStyle {
                        case .ruled:
                            Text(Self.headerTitle(for: section))
                                .textRole(.label)
                                .foregroundStyle(LibraryTokens.ink2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.bottom, 6)
                                .overlay(alignment: .bottom) {
                                    Rectangle()
                                        .fill(LibraryTokens.hairline)
                                        .frame(height: 1)
                                }
                        case .label:
                            // "Monday, Nov 16" (HomeDaySectionLabel), as the
                            // section was grouped.
                            Text(section.label)
                                .textRole(.label)
                                .foregroundStyle(LibraryTokens.ink3)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityAddTraits(.isHeader)
                        }

                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(
                                HomeDayGroupedRows.make(
                                    items: section.items,
                                    id: getID,
                                    showsRowDividers: showsRowDividers
                                )
                            ) { grouped in
                                row(grouped.item)
                                    .id(getID(grouped.item))
                                if grouped.showsDividerAfter {
                                    Divider()
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Capture list

struct HomeCaptureListSection<Item, Row: View>: View {
    let sections: [HomeDaySection<Item>]
    let emptyMessage: String
    var emptyState: HomeListEmptyState? = nil
    let isLoading: Bool
    let isLoadingMore: Bool
    let canLoadMore: Bool
    let getID: (Item) -> AnyHashable
    let onLoadMore: () -> Void
    var showsRowDividers = true
    var headerStyle: HomeDayHeaderStyle = .ruled
    @ViewBuilder let row: (Item) -> Row

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isLoading {
                HStack {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.vertical, 28)
            } else {
                HomeDayGroupedList(
                    sections: sections,
                    emptyMessage: emptyMessage,
                    emptyState: emptyState,
                    getID: getID,
                    sectionSpacing: headerStyle == .label ? 22 : 14,
                    headerSpacing: headerStyle == .label ? 6 : 2,
                    showsRowDividers: showsRowDividers,
                    headerStyle: headerStyle,
                    row: row
                )

                if canLoadMore || isLoadingMore {
                    HomeLoadMoreButton(
                        title: "Load more",
                        isLoading: isLoadingMore,
                        action: onLoadMore
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
