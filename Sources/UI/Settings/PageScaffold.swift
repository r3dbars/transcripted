import SwiftUI

/// The one frame every main-window page sits in: the page title, an optional
/// one-line status sentence, an optional search on the right, optional
/// trailing actions, then the page's content. The title, spacing and column
/// are the same on Meetings, Dictations, Speakers and Stats, so changing pages
/// never moves the title.
///
/// - `status`: one sentence in `TextRole.meta` / ink2. A clause that needs the
///   person is amber (`PageStatus.Clause.needsAttention`); with `onAttention`
///   it is also a link to where the work lives.
/// - `search`: a `HeaderSearchControl` (folded magnifier until opened).
/// - `actions`: buttons or a switch, drawn after the search.
///
/// The detail column (`TranscriptedSettingsView.detailColumn`) already gives
/// every page the same width and side padding; this owns the rest.
struct PageScaffold<Search: View, Actions: View, Content: View>: View {
    let title: String
    var status: PageStatus?
    /// Makes the status' attention clause a link. Nil leaves it plain text.
    var onAttention: (() -> Void)?
    var attentionAutomationIdentifier: String?
    private let search: Search
    private let actions: Actions
    private let content: Content

    init(
        title: String,
        status: PageStatus? = nil,
        onAttention: (() -> Void)? = nil,
        attentionAutomationIdentifier: String? = nil,
        @ViewBuilder search: () -> Search,
        @ViewBuilder actions: () -> Actions,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.status = status
        self.onAttention = onAttention
        self.attentionAutomationIdentifier = attentionAutomationIdentifier
        self.search = search()
        self.actions = actions()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PageScaffoldLayout.contentSpacing) {
            VStack(alignment: .leading, spacing: PageScaffoldLayout.statusSpacing) {
                HStack(alignment: .center, spacing: PageScaffoldLayout.controlSpacing) {
                    Text(title)
                        .textRole(.display)
                        .foregroundStyle(DesignTokens.ink)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: PageScaffoldLayout.controlSpacing)
                    search
                    actions
                }

                if let status {
                    statusLine(status)
                }
            }

            content
        }
    }

    private func statusLine(_ status: PageStatus) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(status.clauses.enumerated()), id: \.offset) { index, clause in
                if index > 0 {
                    Text(PageStatus.separator)
                        .textRole(.meta)
                        .foregroundStyle(DesignTokens.ink2)
                }
                clauseView(clause)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func clauseView(_ clause: PageStatus.Clause) -> some View {
        let text = Text(clause.text)
            .textRole(.meta)
            .foregroundStyle(clause.needsAttention ? DesignTokens.attention : DesignTokens.ink2)
        if clause.needsAttention, let onAttention {
            Button(action: onAttention) { text }
                .buttonStyle(.plain)
                .accessibilityIdentifier(attentionAutomationIdentifier ?? "transcripted.page.attention.link")
        } else {
            text
        }
    }
}

extension PageScaffold where Search == EmptyView {
    /// A page with actions but no search (Stats).
    init(
        title: String,
        status: PageStatus? = nil,
        onAttention: (() -> Void)? = nil,
        attentionAutomationIdentifier: String? = nil,
        @ViewBuilder actions: () -> Actions,
        @ViewBuilder content: () -> Content
    ) {
        self.init(
            title: title,
            status: status,
            onAttention: onAttention,
            attentionAutomationIdentifier: attentionAutomationIdentifier,
            search: { EmptyView() },
            actions: actions,
            content: content
        )
    }
}

extension PageScaffold where Actions == EmptyView {
    /// A page with search but no actions (Dictations, Speakers).
    init(
        title: String,
        status: PageStatus? = nil,
        onAttention: (() -> Void)? = nil,
        attentionAutomationIdentifier: String? = nil,
        @ViewBuilder search: () -> Search,
        @ViewBuilder content: () -> Content
    ) {
        self.init(
            title: title,
            status: status,
            onAttention: onAttention,
            attentionAutomationIdentifier: attentionAutomationIdentifier,
            search: search,
            actions: { EmptyView() },
            content: content
        )
    }
}
