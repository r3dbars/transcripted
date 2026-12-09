// DictationCardPresentation.swift
// Plain decisions behind the Dictations page cards: the metadata line and
// whether Transcribe again is offered. No SwiftUI, so tests call it directly.

import Foundation

enum DictationCardFormatting {
    enum MetadataKind: Equatable {
        case time
        case length
        case words
        case app
        /// A delivery problem, shown in amber.
        case problem
    }

    struct MetadataItem: Equatable, Identifiable {
        let kind: MetadataKind
        let text: String
        var id: String { "\(kind)" }

        /// Length and app step aside while the player is open; the time,
        /// words, and any problem stay.
        var collapsesWhilePlaying: Bool {
            kind == .length || kind == .app
        }
    }

    /// The bar's metadata, in order: length, time, words, app, problem
    /// (length first, as approved for the card). Length is left out until
    /// it's known; the app is left out when the entry doesn't name one.
    static func metadata(
        time: String,
        length: TimeInterval?,
        wordCount: Int,
        appName: String,
        delivery: DictationDelivery
    ) -> [MetadataItem] {
        var items: [MetadataItem] = []
        if let length, length > 0 {
            items.append(MetadataItem(kind: .length, text: lengthText(seconds: length)))
        }
        items.append(MetadataItem(kind: .time, text: time))
        items.append(MetadataItem(kind: .words, text: wordsText(wordCount)))
        let app = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !app.isEmpty, app != "Unknown" {
            items.append(MetadataItem(kind: .app, text: app))
        }
        if let problem = deliveryProblem(delivery) {
            items.append(MetadataItem(kind: .problem, text: problem))
        }
        return items
    }

    /// VoiceOver reads the bar as one sentence.
    static func accessibilitySummary(_ items: [MetadataItem]) -> String {
        items.map(\.text).joined(separator: ", ")
    }

    /// "16 sec", "1 min 24 sec", "32 min", "1 hr 5 min". Minutes and seconds
    /// both show under five minutes; past that, whole minutes.
    static func lengthText(seconds: TimeInterval) -> String {
        let total = max(1, Int(seconds.rounded()))
        if total < 60 {
            return "\(total) sec"
        }
        if total < 300 {
            let minutes = total / 60
            let rest = total % 60
            return rest == 0 ? "\(minutes) min" : "\(minutes) min \(rest) sec"
        }
        let minutes = Int((Double(total) / 60).rounded())
        if minutes < 60 {
            return "\(minutes) min"
        }
        let hours = minutes / 60
        let rest = minutes % 60
        return rest == 0 ? "\(hours) hr" : "\(hours) hr \(rest) min"
    }

    /// Player clock: "0:07", "1:24", "1:02:03".
    static func clockText(seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.isFinite ? seconds.rounded(.down) : 0))
        let hours = total / 3_600
        let minutes = (total % 3_600) / 60
        let rest = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, rest)
        }
        return String(format: "%d:%02d", minutes, rest)
    }

    static func wordsText(_ count: Int) -> String {
        count == 1 ? "1 word" : "\(count) words"
    }

    static func wordCount(of text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).count
    }

    /// The amber note for a take that didn't land in the app. Never claims a
    /// destination: a copied take is on the clipboard, a failed or capped
    /// take was only saved here.
    static func deliveryProblem(_ delivery: DictationDelivery) -> String? {
        switch delivery {
        case .pasted:
            return nil
        case .copied:
            return "copied, not pasted"
        case .failed, .savedWithoutPaste:
            return "saved only"
        }
    }
}

/// Whether a card's ⋯ menu offers Transcribe again, and how it's labeled.
/// The busy rules are the saved-meeting Re-transcribe rules
/// (`SavedMeetingRetranscriptionAvailabilityPolicy`): not while dictating,
/// recording, loading models, or finishing a meeting. One dictation is
/// transcribed again at a time.
enum DictationTranscribeAgainPolicy {
    enum Availability: Equatable {
        /// No kept audio: the item isn't shown.
        case hidden
        case available
        /// This entry is being transcribed again now.
        case running
        case unavailable(reason: String)
    }

    static let anotherRunningReason = "Wait for the other dictation to finish transcribing again."

    static func availability(
        entryID: String,
        hasAudio: Bool,
        runningEntryID: String?,
        globalUnavailableReason: String?
    ) -> Availability {
        guard hasAudio else { return .hidden }
        if runningEntryID == entryID { return .running }
        if let globalUnavailableReason { return .unavailable(reason: globalUnavailableReason) }
        if runningEntryID != nil { return .unavailable(reason: anotherRunningReason) }
        return .available
    }

    /// The menu title, or nil when the item is hidden. A greyed-out menu item
    /// can't show a tooltip, so it says when it'll work again.
    static func menuTitle(for availability: Availability) -> String? {
        switch availability {
        case .hidden:
            return nil
        case .available:
            return "Transcribe again"
        case .running:
            return "Transcribing again\u{2026}"
        case .unavailable(let reason):
            let hint = reason == anotherRunningReason
                ? "after the current one"
                : SavedMeetingRetranscriptionAvailabilityPolicy.menuHint(for: reason)
            return "Transcribe again (\(hint))"
        }
    }

    static func isEnabled(_ availability: Availability) -> Bool {
        availability == .available
    }

    /// A Transcribe again failure in plain words. `canRetry` is false when
    /// running it again can't help (the audio or the entry is gone), so the
    /// alert offers OK instead of Try again.
    struct Failure: Equatable {
        let message: String
        let canRetry: Bool
    }

    static let missingAudio = Failure(
        message: "Transcripted couldn't find this dictation's audio. It may have aged out or been deleted.",
        canRetry: false
    )

    static func failure(for error: Error) -> Failure {
        switch error {
        case let failure as DictationRetranscription.Failure:
            return Failure(message: failure.message, canRetry: failure == .noWords)
        case DictationEntryTextRewrite.RewriteError.entryNotFound:
            return Failure(
                message: "This dictation changed or was deleted while it was being transcribed again, so nothing was saved.",
                canRetry: false
            )
        default:
            return Failure(
                message: "Transcripted couldn't transcribe this dictation again. The original text was kept.",
                canRetry: true
            )
        }
    }
}

/// The Dictations list's day sections, grouped and headed with the page's
/// clock the way the Meetings page's are: "Today", "Yesterday", then the date
/// with its year when it isn't this year. The page refreshes the clock at
/// midnight, so "Today" moves on overnight.
enum DictationsPageSections {
    static func sections(
        _ entries: [SavedDictationEntry],
        clock: MeetingsPageClock
    ) -> [HomeDaySection<SavedDictationEntry>] {
        HomeMeetingCardPresentation.daySections(entries, date: \.createdAt, clock: clock).map { section in
            HomeDaySection(day: section.day, label: section.label, items: section.items.map(\.item))
        }
    }
}

/// Automation ids for the Dictations card's ⋯ menu. The page picks the
/// shell's reveal item by this id, not by its title.
enum DictationRowMenuIdentifier {
    static let reveal = "transcripted.dictations.row.reveal"
    static let transcribeAgain = "transcripted.dictations.row.transcribeAgain"
}

/// Find on the Dictations page: the Meetings matcher (`HomeMeetingListFilter`)
/// over a dictation's text, app, and date words. Dictation bodies are short,
/// so unlike meetings the text itself is searched.
enum DictationSearch {
    static let pageSize = 10
    static let searchingMessage = "Searching all dictations\u{2026}"
    static let noMatchesMessage = "No dictations match your search."

    static func isActive(query: String) -> Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func searchFields(for entry: SavedDictationEntry) -> [String] {
        var fields = [entry.text, HomeMeetingListFilter.dateSearchText(for: entry.createdAt)]
        let app = entry.sourceAppName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !app.isEmpty, app != "Unknown" {
            fields.append(app)
        }
        return fields
    }

    /// Every entry whose fields hold each query word, in the given order.
    static func matches(_ entries: [SavedDictationEntry], query: String) -> [SavedDictationEntry] {
        guard !Task.isCancelled else { return [] }
        let tokens = HomeMeetingListFilter.tokens(in: query)
        guard !tokens.isEmpty else { return entries }
        var matches: [SavedDictationEntry] = []
        for entry in entries {
            guard !Task.isCancelled else { return [] }
            if HomeMeetingListFilter.matches(
                tokens: tokens,
                haystack: HomeMeetingListFilter.haystack(for: searchFields(for: entry))
            ) {
                matches.append(entry)
            }
        }
        return matches
    }

    /// What an empty list says while searching. Doesn't claim "none" before
    /// the pass over every dictation has looked.
    static func emptyMessage(isSearchPassRunning: Bool) -> String {
        isSearchPassRunning ? searchingMessage : noMatchesMessage
    }
}
