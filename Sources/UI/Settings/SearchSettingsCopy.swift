import Foundation

/// Plain-English copy and formatting helpers for the Agent page's Search & Context
/// section (`AgentSearchSection`), kept out of SwiftUI views so they stay easy to test.
enum SearchSettingsCopy {
    static let smartSearchTitle = "Smart search"
    static let smartSearchOnTitle = "Smart search is on"
    static let smartSearchOffTitle = "Smart search is off"
    /// What Smart search does, said plainly on the Agents page card.
    static let smartSearchPlainSummary = "Finds meetings, dictations and writing by meaning, not just exact words. Runs on this Mac."
    /// The model and its download size, as the card's label.
    static let smartSearchModelLabel = "EmbeddingGemma 2 · 310 MB"
    static let smartSearchOffSummary = "Matching exact words only · 310 MB freed"
    static let smartSearchInfoHowItWorks = "Instead of matching only exact words, your AI can find notes by meaning — for example, searching “pricing pushback” finds a meeting where someone said “they balked at the annual tier.”"
    static let smartSearchInfoDetails = "Powered locally by Google EmbeddingGemma 2 (310 MB, Apache 2.0). Automatically indexes new captures in the background and sleeps when idle. Everything stays on this Mac."
    static let turnOffConfirmSubtitle = "Remove the 310 MB download? Search goes back to exact words."

    static let preconnectReassurance = "Connect a tool to search your meetings and dictations locally on this Mac. Nothing leaves your computer."

    static let writingConsentMessage = "Saves what you type as local Markdown so your AI can search it alongside meetings and dictations. Password managers and secure fields are never captured, and secrets are scrubbed before saving."

    static func sourcesSummary(for config: MCPSearchSourcesConfig, writingAvailable: Bool) -> String {
        var names: [String] = []
        if config.meetings { names.append("Meetings") }
        if config.dictations { names.append("Dictations") }
        if config.writing && writingAvailable { names.append("Writing") }
        switch names.count {
        case 0: return "Nothing shared"
        case 3: return "All 3 sources"
        default: return names.joined(separator: " & ")
        }
    }

    static func meetingsSubtitle(enabled: Bool, fileCount: Int, hasLoadedSnapshot: Bool = true) -> String {
        guard enabled else { return "Off" }
        guard hasLoadedSnapshot else { return "" }
        return "\(fileCount)"
    }

    static func meetingsHelp(enabled: Bool, fileCount: Int, hasLoadedSnapshot: Bool = true) -> String {
        guard enabled else { return "Hidden from your AI" }
        guard hasLoadedSnapshot else { return "Meetings searchable by your AI" }
        return fileCount == 1
            ? "1 meeting searchable by your AI"
            : "\(fileCount) meetings searchable by your AI"
    }

    static func dictationsSubtitle(enabled: Bool, dayCount: Int, hasLoadedSnapshot: Bool = true) -> String {
        guard enabled else { return "Off" }
        guard hasLoadedSnapshot else { return "" }
        return dayCount == 1 ? "1 day" : "\(dayCount) days"
    }

    static func dictationsHelp(enabled: Bool, dayCount: Int, hasLoadedSnapshot: Bool = true) -> String {
        guard enabled else { return "Hidden from your AI" }
        guard hasLoadedSnapshot else { return "Dictations searchable by your AI" }
        return dayCount == 1
            ? "1 dictation day searchable by your AI"
            : "\(dayCount) dictation days searchable by your AI"
    }

    static func writingSubtitle(
        searchEnabled: Bool,
        captureEnabled: Bool,
        isPaused: Bool = false,
        pauseResumeTime: String? = nil,
        dayCount: Int,
        pickedAppCount: Int? = nil,
        hasLoadedSnapshot: Bool = true
    ) -> String {
        if !captureEnabled {
            if !hasLoadedSnapshot {
                return ""
            }
            if dayCount == 0 || !searchEnabled {
                return "Off"
            }
            return dayCount == 1 ? "1 day · capture off" : "\(dayCount) days · capture off"
        }
        guard searchEnabled else {
            return isPaused ? "Hidden · paused" : "Hidden · capturing"
        }
        let days = dayCount == 1 ? "1 day" : "\(dayCount) days"
        if isPaused {
            return dayCount > 0 ? "\(days) · paused" : "Paused"
        }
        let base = dayCount > 0 ? days : "On"
        if let pickedAppCount {
            let apps = pickedAppCount == 1 ? "1 app" : "\(pickedAppCount) apps"
            return "\(base) · \(apps)"
        }
        return base
    }

    static func writingHelp(
        searchEnabled: Bool,
        captureEnabled: Bool,
        isPaused: Bool = false,
        pauseResumeTime: String? = nil,
        dayCount: Int,
        pickedAppCount: Int? = nil
    ) -> String {
        if !captureEnabled {
            if dayCount == 0 {
                return "Opt in to save and search what you write on this Mac"
            }
            return searchEnabled
                ? "Saved writing is searchable by your AI; new typing capture is off"
                : "Hidden from your AI"
        }
        guard searchEnabled else {
            guard isPaused else { return "Hidden from your AI · still saving what you type" }
            if let pauseResumeTime {
                return "Hidden from your AI · paused until \(pauseResumeTime)"
            }
            return "Hidden from your AI · writing capture is paused"
        }
        if isPaused {
            if let pauseResumeTime {
                return "Paused until \(pauseResumeTime)"
            }
            return "Writing capture is paused"
        }
        if let pickedAppCount {
            let apps = pickedAppCount == 1 ? "1 picked app" : "\(pickedAppCount) picked apps"
            return "Saving what you type in \(apps) on this Mac"
        }
        return "Saving what you type locally on this Mac"
    }

    static func indexingSubtitle(done: Int?, total: Int?) -> String {
        if let done, let total, total > 0 {
            return "Indexing \(done)/\(total)…"
        }
        return "Indexing…"
    }

    static func readySummary(searchableCount: Int, embeddedFiles: Int, isIndexing: Bool, indexDone: Int?, indexTotal: Int?) -> String {
        if isIndexing {
            return indexingSubtitle(done: indexDone, total: indexTotal)
        }
        if searchableCount == 0 {
            return "On"
        }
        if embeddedFiles >= searchableCount {
            let noun = searchableCount == 1 ? "file" : "files"
            return "On · \(searchableCount) \(noun)"
        }
        return "On · \(embeddedFiles)/\(searchableCount)"
    }

    /// Plain-English per-file status shown ONLY when Smart search is on.
    static func fileStatusLabel(for file: SearchIndexFile, smarterSearchOn: Bool) -> String? {
        guard smarterSearchOn else { return nil }
        switch file.indexState {
        case "meaning":
            return "Ready"
        case "indexing":
            return "Getting ready…"
        default:
            return "Not yet"
        }
    }

    static func abbreviatedPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}
