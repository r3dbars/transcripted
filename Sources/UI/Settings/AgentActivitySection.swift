import SwiftUI

/// Loads the local agent activity log for the Agents page: the newest calls
/// for "Recent agent activity" and each tool's last use for the connected rows.
///
/// The log is a file the MCP helper appends to (`AgentActivityLog`). Reading,
/// parsing and clearing run on `AgentActivityLogQueue`, a dedicated serial
/// queue (the log's lock can wait, which must never block the main thread or
/// Swift's shared pool), and only while the page is open. A poll that finds
/// the file unchanged parses nothing and publishes nothing.
@MainActor
final class AgentActivityModel: ObservableObject {
    @Published private(set) var rows: [AgentActivityPresentation.Row] = []
    @Published private(set) var lastUsed: [AgentMCPAgent: Date] = [:]
    /// What "4m ago" is measured against. Moves only when the log changes or
    /// a minute has passed, so an idle page doesn't redraw every poll.
    @Published private(set) var now: Date
    @Published private(set) var hasLoaded = false
    @Published private(set) var clearFailed = false

    static let pollInterval: Duration = .seconds(5)
    static let nowStep: TimeInterval = 60

    private let fileURL: URL
    private let clock: () -> Date
    private var polling: Task<Void, Never>?
    private var stamp: FileStamp?
    private var generation = 0

    private struct FileStamp: Equatable {
        let size: Int
        let modified: Date
        let inode: UInt64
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
        self.now = clock()
    }

    func appear() {
        guard polling == nil else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                // Holds the model only for one refresh, so a model freed
                // without `disappear()` ends the loop instead of leaking it.
                guard let model = self else { return }
                await model.refresh()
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
        clearFailed = false
    }

    func refresh() async {
        let url = fileURL
        let known = stamp
        let loadedBefore = hasLoaded
        let capturedGeneration = generation
        let snapshot = await AgentActivityLogQueue.run { () -> Snapshot? in
            let current = Self.stamp(of: url)
            if loadedBefore, current == known { return nil }
            return Snapshot(stamp: current, entries: AgentActivityLog.read(from: url))
        }
        guard capturedGeneration == generation else { return }
        let time = clock()
        guard let snapshot else {
            if time.timeIntervalSince(now) >= Self.nowStep || time < now { now = time }
            return
        }
        now = time
        stamp = snapshot.stamp
        rows = AgentActivityPresentation.rows(from: snapshot.entries)
        lastUsed = AgentActivityPresentation.lastUsed(in: snapshot.entries)
        hasLoaded = true
    }

    /// Deletes the log. The page empties at once; if the delete fails (the
    /// helper held the lock too long), the rows come back with a notice. If
    /// the page closes first, nothing more happens.
    func clear() {
        let url = fileURL
        generation += 1
        let clearGeneration = generation
        let previousRows = rows
        let previousLastUsed = lastUsed
        rows = []
        lastUsed = [:]
        clearFailed = false
        Task { [weak self] in
            let succeeded = await AgentActivityLogQueue.run { () -> Bool in
                (try? AgentActivityLog.clear(at: url)) != nil
            }
            guard let self, self.generation == clearGeneration else { return }
            if succeeded {
                self.stamp = nil
                self.hasLoaded = false
                await self.refresh()
            } else {
                self.rows = previousRows
                self.lastUsed = previousLastUsed
                self.clearFailed = true
            }
        }
    }

    private nonisolated static func stamp(of url: URL) -> FileStamp? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return FileStamp(
            size: Int(info.st_size),
            modified: Date(
                timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                    + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
            ),
            inode: UInt64(info.st_ino)
        )
    }
}

/// The one serial queue the app touches the agent activity log on: page
/// reads, Clear, and the prune when a source is turned off or writing is
/// deleted. Its lock can wait up to half a second, so it never runs on the
/// main thread or Swift's cooperative pool.
enum AgentActivityLogQueue {
    private static let queue = DispatchQueue(label: "com.transcripted.agent-activity-log", qos: .utility)

    static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    /// Drops what the log says about these capture kinds (calls that read
    /// or returned them). Fire and forget.
    static func forget(kinds: Set<String>, supportRoot: URL) {
        guard !kinds.isEmpty else { return }
        let url = AgentActivityLog.fileURL(supportRoot: supportRoot)
        queue.async {
            try? AgentActivityLog.removeEntries(at: url) { entry in
                kinds.contains { entry.touches(kind: $0) }
            }
        }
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

            Text("Calls made through Transcripted's connection: what kind, and how many captures came back. No search words or titles. Kept only on this Mac, newest \(AgentActivityLog.maxEntries).")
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
