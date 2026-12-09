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
    /// appended. A rule saved elsewhere wins over an unsaved row for the same
    /// words (that row takes the saved rule, same id); `conflicted` says so.
    static func merging(
        _ rows: [CorrectionDraftRow],
        outsideChange change: CustomDictionaryOutsideChange
    ) -> (rows: [CorrectionDraftRow], conflicted: Bool) {
        var kept = rows.filter { row in
            guard let entry = row.dictionaryEntry else { return true }
            return !change.removedKeys.contains(CustomDictionaryFormat.matchKey(entry.spoken))
        }
        var conflicted = false
        for entry in change.added {
            let key = CustomDictionaryFormat.matchKey(entry.spoken)
            if let index = kept.firstIndex(where: { $0.dictionaryEntry.map { CustomDictionaryFormat.matchKey($0.spoken) } == key }) {
                if kept[index].dictionaryEntry != entry {
                    kept[index] = CorrectionDraftRow(id: kept[index].id, spoken: entry.spoken, replacement: entry.replacement)
                    conflicted = true
                }
                continue
            }
            // Fill a trailing blank row first, so the list doesn't grow a gap.
            if let last = kept.last, last.spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               last.replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                kept.insert(CorrectionDraftRow(entry: entry), at: kept.count - 1)
            } else {
                kept.append(CorrectionDraftRow(entry: entry))
            }
        }
        return (kept.isEmpty ? [CorrectionDraftRow()] : kept, conflicted)
    }

    /// A row whose words hold a rule delimiter would save as a different
    /// rule, so it stays on screen unsaved (the editor says why).
    var containsRuleDelimiter: Bool {
        CustomDictionaryFormat.containsRuleDelimiter(spoken) || CustomDictionaryFormat.containsRuleDelimiter(replacement)
    }

    static func rawText(from rows: [CorrectionDraftRow]) -> String {
        rows.compactMap { row in
            let spoken = row.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
            let replacement = row.replacement.trimmingCharacters(in: .whitespacesAndNewlines)

            guard !spoken.isEmpty, !row.containsRuleDelimiter else { return nil }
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

