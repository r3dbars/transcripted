import SwiftUI

/// Loads the local agent activity log for the Agents page: the newest calls
/// for "Recent agent activity" and each tool's last use for the connected rows.
///
/// The log is a file the MCP helper appends to (`AgentActivityLog`). Reading
/// and parsing happen off the main thread, only while the page is open, and a
/// poll that finds the file unchanged parses nothing.
@MainActor
final class AgentActivityModel: ObservableObject {
    @Published private(set) var rows: [AgentActivityPresentation.Row] = []
    @Published private(set) var lastUsed: [AgentMCPAgent: Date] = [:]
    /// What "4m ago" is measured against; refreshed with each poll.
    @Published private(set) var now = Date()
    @Published private(set) var hasLoaded = false
    @Published private(set) var clearFailed = false

    static let pollInterval: Duration = .seconds(5)

    private let fileURL: URL
    private let clock: () -> Date
    private var polling: Task<Void, Never>?
    private var stamp: FileStamp?
    private var generation = 0

    private struct FileStamp: Equatable {
        let size: Int
        let modified: Date
    }

    private struct Snapshot: Sendable {
        let stamp: FileStamp?
        let entries: [AgentActivityEntry]
    }

    init(
        fileURL: URL = AgentActivityLog.fileURL(supportRoot: FileManager.default.transcriptedAppSupportRootURL),
        clock: @escaping () -> Date = { Date() }
    ) {
        self.fileURL = fileURL
        self.clock = clock
    }

    func appear() {
        guard polling == nil else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: Self.pollInterval)
            }
        }
    }

    func disappear() {
        polling?.cancel()
        polling = nil
        generation += 1
        rows = []
        lastUsed = [:]
        stamp = nil
        hasLoaded = false
    }

    func refresh() async {
        let url = fileURL
        let known = stamp
        let capturedGeneration = generation
        let snapshot = await Task.detached(priority: .utility) { () -> Snapshot? in
            let current = Self.stamp(of: url)
            if current == known, current != nil { return nil }
            return Snapshot(stamp: current, entries: AgentActivityLog.read(from: url))
        }.value
        guard capturedGeneration == generation else { return }
        now = clock()
        guard let snapshot else { return }
        stamp = snapshot.stamp
        rows = AgentActivityPresentation.rows(from: snapshot.entries)
        lastUsed = AgentActivityPresentation.lastUsed(in: snapshot.entries)
        hasLoaded = true
    }

    /// Deletes the log. The page empties at once; if the delete fails (the
    /// helper held the lock too long), the rows come back with a notice.
    func clear() {
        let url = fileURL
        generation += 1
        let previousRows = rows
        let previousLastUsed = lastUsed
        rows = []
        lastUsed = [:]
        clearFailed = false
        Task { [weak self] in
            let succeeded = await Task.detached(priority: .userInitiated) { () -> Bool in
                do {
                    try AgentActivityLog.clear(at: url)
                    return true
                } catch {
                    return false
                }
            }.value
            guard let self else { return }
            if succeeded {
                self.stamp = nil
                await self.refresh()
            } else {
                self.rows = previousRows
                self.lastUsed = previousLastUsed
                self.clearFailed = true
            }
        }
    }

    private nonisolated static func stamp(of url: URL) -> FileStamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? Int,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        return FileStamp(size: size, modified: modified)
    }
}

/// "Recent agent activity": the newest calls AI tools made, from the local
/// log, with Clear. Everything shown stays on this Mac.
struct AgentActivitySection: View {
    @ObservedObject var model: AgentActivityModel

    var body: some View {
        VStack(alignment: .leading, spacing: AgentsPageLayout.labelToCard) {
            HStack(alignment: .firstTextBaseline) {
                LibrarySectionLabel(text: "Recent agent activity")
                Spacer(minLength: AgentsPageLayout.labelToCard)
                if !model.rows.isEmpty {
                    Button("Clear") { model.clear() }
                        .buttonStyle(.transcriptedQuiet)
                        .controlSize(.small)
                        .help("Delete this list from this Mac")
                        .accessibilityIdentifier("transcripted.settings.agent.activity.clear")
                }
            }

            SettingsCard {
                if model.rows.isEmpty {
                    Text(emptyLine)
                        .font(LibraryTokens.meta)
                        .foregroundStyle(LibraryTokens.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, AgentsPageLayout.rowHorizontal)
                        .padding(.vertical, AgentsPageLayout.rowVertical)
                        .accessibilityIdentifier("transcripted.settings.agent.activity.empty")
                } else {
                    ForEach(Array(model.rows.enumerated()), id: \.element.id) { index, row in
                        if index > 0 { SettingsRowHairline() }
                        activityRow(row)
                    }
                }
            }

            if model.clearFailed {
                Label("Couldn't clear the list. Try again in a moment.", systemImage: "exclamationmark.triangle.fill")
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.attention)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("Calls made through Transcripted's connection. Kept only on this Mac, newest \(AgentActivityLog.maxEntries). Never sent anywhere.")
                .font(LibraryTokens.small)
                .foregroundStyle(LibraryTokens.ink3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, AgentsPageLayout.labelToCard / 2)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.settings.agent.activity")
    }

    private var emptyLine: String {
        model.hasLoaded
            ? "Nothing yet. When an AI tool searches or reads your captures, it shows up here."
            : "Checking…"
    }

    private func activityRow(_ row: AgentActivityPresentation.Row) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: AgentsPageLayout.iconGap) {
            VStack(alignment: .leading, spacing: AgentsPageLayout.lineGap) {
                Text(row.title)
                    .font(LibraryTokens.body)
                    .foregroundStyle(LibraryTokens.ink)
                    .lineLimit(2)
                Text(secondLine(row))
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink2)
                    .lineLimit(2)
            }
            Spacer(minLength: AgentsPageLayout.iconGap)
            Text(AgentActivityPresentation.timeLabel(row.at, now: model.now))
                .font(LibraryTokens.metaNumeric)
                .foregroundStyle(LibraryTokens.ink3)
        }
        .padding(.horizontal, AgentsPageLayout.rowHorizontal)
        .padding(.vertical, AgentsPageLayout.compactRowVertical)
        .accessibilityElement(children: .combine)
    }

    private func secondLine(_ row: AgentActivityPresentation.Row) -> String {
        [row.client, row.detail].compactMap { $0 }.joined(separator: " · ")
    }
}
