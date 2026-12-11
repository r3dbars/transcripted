import Foundation

// Link between Stats / Today items and the Dictations page so clicking a
// dictation item can locate and scroll to its saved entry.

extension TodayRecentItem {
    /// `TodayViewModel` builds dictation row ids as this prefix plus the entry id.
    static let dictationIDPrefix = "dictation-"
}

/// How long the Dictations page keeps loading older entries to find a
/// requested entry.
enum TodayDictationRevealPolicy {
    static let maximumExtraPages = 30
    static let giveUpAfter: Duration = .seconds(10)
}
