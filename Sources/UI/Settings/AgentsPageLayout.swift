import SwiftUI

/// The Agents page's spacing, in one place. `DesignTokens` has no spacing
/// scale yet, so the page's repeated values live here instead of as numbers
/// scattered through its views; when a shared scale lands these become
/// aliases of it.
enum AgentsPageLayout {
    /// Gap between the page's sections.
    static let sectionSpacing: CGFloat = 22
    /// Gap from a section label to its card.
    static let labelToCard: CGFloat = 8
    /// Inside a card row.
    static let rowHorizontal: CGFloat = 14
    static let rowVertical: CGFloat = 11
    static let compactRowVertical: CGFloat = 10
    /// Between a row's icon or dot and its text.
    static let iconGap: CGFloat = 12
    static let iconColumnWidth: CGFloat = 20
    /// Hairlines under icon rows start at the text, not the icon.
    static let hairlineInset: CGFloat = 44
    /// Gap between the three source cards.
    static let cardGap: CGFloat = 8
    /// Inside a source card.
    static let cardPadding: CGFloat = 12
    /// Inside a small chip such as the model label.
    static let chipHorizontal: CGFloat = 6
    static let chipVertical: CGFloat = 2
    /// The stream dot beside a source's name.
    static let dotSize: CGFloat = 7
    /// Between the stacked lines of one row.
    static let lineGap: CGFloat = 2
}

extension AgentMCPAgent {
    /// The icon on the Agents page rows.
    var settingsSymbolName: String {
        switch self {
        case .claudeDesktop: return "bubble.left.and.text.bubble.right"
        case .claudeCode: return "terminal"
        case .codex: return "chevron.left.forwardslash.chevron.right"
        case .cursor: return "cursorarrow.rays"
        }
    }
}
