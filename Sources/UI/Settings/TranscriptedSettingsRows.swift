import AppKit
import SwiftUI

struct AutoEnterAppCandidate: Identifiable, Equatable {
    let bundleID: String
    let name: String

    var id: String { bundleID }

    static func runningApps() async -> [AutoEnterAppCandidate] {
        let apps = await RunningApplicationsReader.regularApplicationsWithNames(
            excludingBundleID: Bundle.main.bundleIdentifier
        )
        return candidates(from: apps)
    }

    static func candidates(from apps: [RunningApplicationDisplayInfo]) -> [AutoEnterAppCandidate] {
        var seen = Set<String>()
        return apps
            .compactMap { app -> AutoEnterAppCandidate? in
                guard seen.insert(app.bundleIdentifier).inserted else { return nil }
                return AutoEnterAppCandidate(
                    bundleID: app.bundleIdentifier,
                    name: app.localizedName ?? app.bundleIdentifier
                )
            }
            .sorted { lhs, rhs in
                lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
    }
}

struct CorrectionDraftRow: Identifiable, Equatable {
    let id: UUID
    var spoken: String
    var replacement: String

    init(id: UUID = UUID(), spoken: String = "", replacement: String = "") {
        self.id = id
        self.spoken = spoken
        self.replacement = replacement
    }

    init(entry: CustomDictionaryEntry) {
        self.init(spoken: entry.spoken, replacement: entry.replacement)
    }

    /// The dictionary rule this row saves as, or nil while it's still blank.
    var dictionaryEntry: CustomDictionaryEntry? {
        CustomDictionaryPreferences.entries(from: Self.rawText(from: [self])).first
    }

    static func rows(from rawText: String) -> [CorrectionDraftRow] {
        let rows = CustomDictionaryPreferences.entries(from: rawText).map(CorrectionDraftRow.init(entry:))
        return rows.isEmpty ? [CorrectionDraftRow()] : rows
    }

    /// `rows` with a change made elsewhere folded in: rows keep their ids
    /// (and the past-meetings Undo keyed to them), blank and in-progress rows
    /// stay, rules removed elsewhere go, and rules added elsewhere are
    /// appended unless a row already has that heard phrase.
    static func merging(_ rows: [CorrectionDraftRow], outsideChange change: CustomDictionaryOutsideChange) -> [CorrectionDraftRow] {
        var kept = rows.filter { row in
            guard let entry = row.dictionaryEntry else { return true }
            return !change.removedKeys.contains(CustomDictionaryFormat.matchKey(entry.spoken))
        }
        var keys = Set(kept.compactMap { $0.dictionaryEntry.map { CustomDictionaryFormat.matchKey($0.spoken) } })
        for entry in change.added where keys.insert(CustomDictionaryFormat.matchKey(entry.spoken)).inserted {
            // Fill a trailing blank row first, so the list doesn't grow a gap.
            if let last = kept.last, last.spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               last.replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                kept.insert(CorrectionDraftRow(entry: entry), at: kept.count - 1)
            } else {
                kept.append(CorrectionDraftRow(entry: entry))
            }
        }
        return kept.isEmpty ? [CorrectionDraftRow()] : kept
    }

    static func rawText(from rows: [CorrectionDraftRow]) -> String {
        rows.compactMap { row in
            let spoken = row.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
            let replacement = row.replacement.trimmingCharacters(in: .whitespacesAndNewlines)

            guard !spoken.isEmpty else { return nil }
            if replacement.isEmpty || replacement == spoken {
                return spoken
            }
            return "\(spoken) -> \(replacement)"
        }
        .joined(separator: "\n")
    }
}

struct CorrectionEditorRow: View {
    @Binding var spoken: String
    @Binding var replacement: String
    let onRemove: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            TextField("okay ours", text: $spoken)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(Text("Mistake"))

            TextField("OKRs", text: $replacement)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(Text("Fix"))

            Button(role: .destructive, action: onRemove) {
                Image(systemName: "minus.circle.fill")
                    .foregroundStyle(.secondary)
                    .frame(width: LibraryTokens.minimumHitTarget, height: LibraryTokens.minimumHitTarget)
            }
            .buttonStyle(SettingsHoverButtonStyle(tone: .destructive))
            .accessibilityLabel(Text("Remove correction"))
            .help("Remove this correction.")
        }
    }
}

