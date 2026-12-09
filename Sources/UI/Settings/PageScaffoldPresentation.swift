import Foundation

/// The one-line status sentence under a page title (`PageScaffold`).
///
/// One sentence, plain words, clauses joined by " · ". A clause is plain
/// (ink2) unless it needs the person, and only then is it attention (amber):
/// "3 voices to name". Foundation-pure so the wording can be fast-tested.
struct PageStatus: Equatable {
    struct Clause: Equatable {
        let text: String
        let needsAttention: Bool
    }

    static let separator = " \u{00B7} "

    let clauses: [Clause]

    var isEmpty: Bool { clauses.isEmpty }

    /// The whole sentence as plain text, for VoiceOver.
    var plainText: String {
        clauses.map(\.text).joined(separator: Self.separator)
    }

    /// Plain and attention clauses in reading order. A blank clause is
    /// dropped, so a page with nothing to say shows no status at all.
    init(plain: String? = nil, attention: String? = nil) {
        var clauses: [Clause] = []
        if let plain = Self.trimmed(plain) {
            clauses.append(Clause(text: plain, needsAttention: false))
        }
        if let attention = Self.trimmed(attention) {
            clauses.append(Clause(text: attention, needsAttention: true))
        }
        self.clauses = clauses
    }

    /// The status for a page, or nil when it has nothing to say.
    static func make(plain: String? = nil, attention: String? = nil) -> PageStatus? {
        let status = PageStatus(plain: plain, attention: attention)
        return status.isEmpty ? nil : status
    }

    private static func trimmed(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Spacing every page shares, so a page change never moves the title.
enum PageScaffoldLayout {
    /// Title row to status line.
    static let statusSpacing: CGFloat = 8
    /// Title block to the page's content.
    static let contentSpacing: CGFloat = 24
    /// Between the title and the controls on its right, and between controls.
    static let controlSpacing: CGFloat = 8
}
