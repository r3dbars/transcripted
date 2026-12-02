import Foundation

/// Plain-English copy and formatting helpers for the Agent page's Search & Context
/// section (`AgentSearchSection`), kept out of SwiftUI views so they stay easy to test.
enum SearchSettingsCopy {
    static let smartSearchTitle = "Smart search"
    static let smartSearchOnTitle = "Smart search is on"
    static let smartSearchOffTitle = "Smart search is off"
    static let smartSearchOffSummary = "Matching exact words only · 310 MB freed"
    static let smartSearchInfoHowItWorks = "Instead of matching only exact words, your AI can find notes by meaning — for example, searching “pricing pushback” finds a meeting where someone said “they balked at the annual tier.”"
    static let smartSearchInfoDetails = "Powered locally by Google EmbeddingGemma 2 (310 MB, Apache 2.0). Automatically indexes new captures in the background and sleeps when idle. Everything stays on this Mac."
    static let turnOffConfirmSubtitle = "Remove the 310 MB download? Search goes back to exact words."

    static let preconnectReassurance = "Once connected, your AI can search your meetings and dictations locally on this Mac — including by meaning, not just exact words. Nothing leaves your computer."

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

    static func meetingsSubtitle(enabled: Bool, fileCount: Int) -> String {
        guard enabled else { return "Off · hidden from AI" }
        return fileCount == 1 ? "1 meeting" : "\(fileCount) meetings"
    }

    static func dictationsSubtitle(enabled: Bool, dayCount: Int) -> String {
        guard enabled else { return "Off · hidden from AI" }
        return dayCount == 1 ? "1 day" : "\(dayCount) days"
    }

    static func writingSubtitle(
        searchEnabled: Bool,
        captureEnabled: Bool,
        isPaused: Bool = false,
        pauseResumeTime: String? = nil,
        dayCount: Int,
        hasLoadedSnapshot: Bool = true
    ) -> String {
        if !captureEnabled {
            if !hasLoadedSnapshot {
                return searchEnabled ? "On" : "Off"
            }
            if dayCount == 0 {
                return "Off · opt in to save & search what you write"
            }
            guard searchEnabled else { return "Off · hidden from AI" }
            return dayCount == 1 ? "1 saved day · capture off" : "\(dayCount) saved days · capture off"
        }
        guard searchEnabled else {
            return "Hidden from AI · still saving what you type"
        }
        if isPaused {
            let until = pauseResumeTime.map { " until \($0)" } ?? ""
            return dayCount > 0 ? "\(dayCount == 1 ? "1 day" : "\(dayCount) days") · paused\(until)" : "Paused\(until)"
        }
        let days = dayCount == 1 ? "1 day" : "\(dayCount) days"
        return dayCount > 0 ? "\(days) · saving what you type" : "On · saving what you type"
    }

    static func indexingSubtitle(done: Int?, total: Int?) -> String {
        if let done, let total, total > 0 {
            return "Getting your notes ready · \(done) of \(total) · exact-word search already works"
        }
        return "Getting your notes ready · exact-word search already works"
    }

    static func readySummary(searchableCount: Int, embeddedFiles: Int, isIndexing: Bool, indexDone: Int?, indexTotal: Int?) -> String {
        if isIndexing {
            return indexingSubtitle(done: indexDone, total: indexTotal)
        }
        if searchableCount == 0 {
            return "Ready for new notes · runs on this Mac"
        }
        if embeddedFiles >= searchableCount {
            let noun = searchableCount == 1 ? "file" : "files"
            return "\(searchableCount) \(noun) searchable by meaning · runs on this Mac"
        }
        return "\(embeddedFiles) of \(searchableCount) files searchable by meaning · runs on this Mac"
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
