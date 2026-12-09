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
    init(count: String? = nil, plain: String? = nil, attention: String? = nil) {
        var clauses: [Clause] = []
        if let count = Self.trimmed(count) {
            clauses.append(Clause(text: count, needsAttention: false))
        }
        if let plain = Self.trimmed(plain) {
            clauses.append(Clause(text: plain, needsAttention: false))
        }
        if let attention = Self.trimmed(attention) {
            clauses.append(Clause(text: attention, needsAttention: true))
        }
        self.clauses = clauses
    }

    /// The status for a page, or nil when it has nothing to say.
    static func make(count: String? = nil, plain: String? = nil, attention: String? = nil) -> PageStatus? {
        let status = PageStatus(count: count, plain: plain, attention: attention)
        return status.isEmpty ? nil : status
    }

    private static func trimmed(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// The quiet count clause that opens a page's status line. Each returns nil
/// while a count is unknown (still loading) or zero, so the empty state
/// speaks alone instead of "0 meetings".
enum PageCountLine {
    /// "142 meetings · 61 hours", "1 meeting", "3 meetings · 42 min".
    static func meetings(_ totals: StatsLibraryTotals?) -> String? {
        guard let totals, totals.meetings > 0 else { return nil }
        let count = noun(totals.meetings, "meeting", "meetings")
        guard let length = length(seconds: totals.meetingSeconds) else { return count }
        return count + PageStatus.separator + length
    }

    static func dictations(_ totals: StatsLibraryTotals?) -> String? {
        guard let totals, totals.dictations > 0 else { return nil }
        return noun(totals.dictations, "dictation", "dictations")
    }

    static func people(_ count: Int?) -> String? {
        guard let count, count > 0 else { return nil }
        return noun(count, "person", "people")
    }

    /// "42 min" under an hour, then whole hours: "1 hour", "61 hours".
    static func length(seconds: Int) -> String? {
        guard seconds >= 60 else { return nil }
        let minutes = Int((Double(seconds) / 60).rounded())
        if minutes < 60 { return "\(minutes) min" }
        return noun(Int((Double(seconds) / 3_600).rounded()), "hour", "hours")
    }

    private static func noun(_ value: Int, _ singular: String, _ plural: String) -> String {
        TodayCopy.count(value, singular: singular, plural: plural)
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
