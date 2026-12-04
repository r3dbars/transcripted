// DictionaryRequestPrompt.swift
// The small, non-modal card that asks "Add N words from your AI assistant?"
// when the MCP helper has staged dictionary words (CustomDictionaryRequests).
// Only Add writes them, through the same transaction as Settings and the
// CLI. Ignore deletes the request. Requests that wait expire after 7 days;
// the app shows any still waiting a few seconds after it opens.
//
// The words are private, so the panel stays out of screen capture.

import AppKit
import SwiftUI

@MainActor
final class DictionaryRequestCenter {
    static let shared = DictionaryRequestCenter()

    private var folder: URL?
    private var source: DispatchSourceFileSystemObject?
    private var rescanTimer: Timer?
    private var panel: DictionaryRequestPanel?
    private var showing: CustomDictionaryRequest?
    private var problem: String?
    /// The answer card after an Add that left words out.
    private var result: DictionaryRequestPromptContent?
    private var busy = false

    /// Internal (not private) so the fast tests can build a panel.
    init() {}

    /// Watches `dictionary-requests/` in the app's Application Support folder
    /// (the container folder in a harness). The app skips this entirely
    /// for automated launches.
    func startForThisApp() {
        start(folder: FileManager.default.transcriptedAppSupportRootURL
            .appendingPathComponent(CustomDictionaryRequestInbox.folderName, isDirectory: true))
    }

    /// Starts watching `folder`. Call once, after launch; nothing is read or
    /// shown for `firstScanDelaySeconds`.
    func start(folder: URL) {
        guard self.folder == nil else { return }
        self.folder = folder
        DispatchQueue.main.asyncAfter(deadline: .now() + DictionaryRequestPromptPolicy.firstScanDelaySeconds) { [weak self] in
            self?.beginWatching()
        }
    }

    private func beginWatching() {
        guard let folder else { return }
        Task { [weak self] in
            let fd = await Self.offMain { Self.openWatchedFolder(folder) }
            guard let self else {
                if fd >= 0 { close(fd) }
                return
            }
            self.watch(descriptor: fd)
        }
    }

    private func watch(descriptor fd: Int32) {
        if fd >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write], queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.scan() }
            }
            source.setCancelHandler { close(fd) }
            source.resume()
            self.source = source
        }
        rescanTimer = Timer.scheduledTimer(
            withTimeInterval: DictionaryRequestPromptPolicy.rescanIntervalSeconds,
            repeats: true
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scan() }
        }
        scan()
    }

    /// Reads the folder off the main thread, then shows the oldest request
    /// if nothing is on screen (or hides a request that went away).
    private func scan() {
        guard let folder else { return }
        Task { [weak self] in
            let pending = await Self.offMain { CustomDictionaryRequestInbox.pending(in: folder) }
            self?.show(pending)
        }
    }

    private func show(_ pending: [CustomDictionaryRequest]) {
        guard !busy, result == nil else { return }
        if let showing, pending.contains(where: { $0.id == showing.id }) {
            return
        }
        problem = nil
        showing = pending.first
        render()
    }

    private func render() {
        let content: DictionaryRequestPromptContent
        if let result {
            content = result
        } else if let request = showing {
            content = DictionaryRequestPromptContent(request: request, problem: problem)
        } else {
            panel?.orderOut(nil)
            return
        }
        let panel = panel ?? makePanel()
        self.panel = panel
        let view = DictionaryRequestPromptView(
            content: content,
            onAdd: { [weak self] in self?.add() },
            onIgnore: { [weak self] in self?.ignore() },
            onDone: { [weak self] in self?.dismissResult() }
        )
        let host = FirstMouseHostingView(rootView: view)
        let size = host.fittingSize
        panel.contentView = host
        panel.setContentSize(size)
        panel.setFrameOrigin(Self.origin(for: size))
        panel.orderFrontRegardless()
        NSAccessibility.post(
            element: panel,
            notification: .announcementRequested,
            userInfo: [.announcement: content.accessibilityValue]
        )
    }

    private func add() {
        guard let request = showing, let folder, !busy else { return }
        busy = true
        Task { [weak self] in
            // The transaction takes the dictionary lock and checks the rules
            // with regexes, so it runs off the main thread.
            let outcome = await Self.offMain { () -> CustomDictionaryApproval.Outcome in
                // A card can sit on screen for days: check the request is
                // still waiting (not expired or answered) before writing.
                guard CustomDictionaryRequestInbox.isWaiting(id: request.id, in: folder) else { return .gone }
                let outcome = CustomDictionaryApproval.add(request)
                if DictionaryRequestPromptPolicy.afterAdd(outcome) == .done {
                    CustomDictionaryRequestInbox.remove(id: request.id, in: folder)
                }
                return outcome
            }
            guard let self else { return }
            self.busy = false
            switch DictionaryRequestPromptPolicy.afterAdd(outcome) {
            case .done:
                self.showing = nil
                self.render()
                self.scan()
            case .doneWithResult(let title, let detail):
                self.showing = nil
                self.result = DictionaryRequestPromptContent(result: title, detail: detail)
                self.render()
            case .keep(let problem):
                self.problem = problem
                self.render()
            }
        }
    }

    private func dismissResult() {
        result = nil
        render()
        scan()
    }

    private func ignore() {
        guard let request = showing, let folder, !busy else { return }
        busy = true
        Task { [weak self] in
            await Self.offMain { CustomDictionaryRequestInbox.remove(id: request.id, in: folder) }
            guard let self else { return }
            self.busy = false
            self.showing = nil
            self.render()
            self.scan()
        }
    }

    /// Creates the folder (owner-only) if needed and opens it for events.
    private nonisolated static func openWatchedFolder(_ folder: URL) -> Int32 {
        try? FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return open(folder.path, O_EVTONLY)
    }

    /// File and lock work, one at a time, off the main thread.
    private nonisolated static let ioQueue = DispatchQueue(label: "transcripted.dictionary-requests", qos: .utility)

    private nonisolated static func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            ioQueue.async { continuation.resume(returning: work()) }
        }
    }

    func makePanel() -> DictionaryRequestPanel {
        DictionaryRequestPanel(
            contentRect: NSRect(x: 0, y: 0, width: DictionaryRequestPromptView.width, height: 160),
            styleMask: [],
            backing: .buffered,
            defer: true
        )
    }

    /// Top right of the screen under the pointer, below the menu bar, where
    /// macOS puts its own notices.
    private static func origin(for size: NSSize) -> NSPoint {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let inset: CGFloat = 12
        return NSPoint(x: visible.maxX - size.width - inset, y: visible.maxY - size.height - inset)
    }
}

/// Internal (not private) so the fast tests can build one and check it stays
/// out of screen capture.
final class DictionaryRequestPanel: NSPanel {
    override init(
        contentRect: NSRect,
        styleMask style: NSWindow.StyleMask,
        backing backingStoreType: NSWindow.BackingStoreType,
        defer flag: Bool
    ) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .fullSizeContentView, .borderless],
            backing: .buffered,
            defer: flag
        )
        level = .floating
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        hidesOnDeactivate = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        sharingType = .none
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Buttons answer the first click even though the panel never becomes key.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct DictionaryRequestPromptView: View {
    static let width: CGFloat = 340
    /// Taller lists scroll; every rule stays readable before Add.
    static let maxListHeight: CGFloat = 260

    /// Room for the wrapped lines (about 46 characters a row at this
    /// width), capped; a longer list scrolls.
    static func listHeight(for lines: [String]) -> CGFloat {
        let rows = lines.reduce(0) { $0 + max(1, Int((Double($1.count) / 46).rounded(.up))) }
        let height = CGFloat(rows) * 16 + CGFloat(max(lines.count - 1, 0)) * 4
        return min(maxListHeight, height)
    }

    let content: DictionaryRequestPromptContent
    let onAdd: () -> Void
    let onIgnore: () -> Void
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(content.title)
                    .font(TextRole.body.font(weight: .semibold))
                    .foregroundStyle(DesignTokens.ink)
                Text(content.subtitle)
                    .font(TextRole.small.font())
                    .foregroundStyle(DesignTokens.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !content.lines.isEmpty {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(content.lines.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(TextRole.meta.font())
                                .foregroundStyle(DesignTokens.ink)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(height: Self.listHeight(for: content.lines))
            }

            if let problem = content.problem {
                Text(problem)
                    .font(TextRole.small.font())
                    .foregroundStyle(DesignTokens.attention)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Spacer()
                if content.isResult {
                    Button(content.doneTitle, action: onDone)
                        .buttonStyle(.transcriptedPrimary)
                } else {
                    Button(content.ignoreTitle, action: onIgnore)
                        .buttonStyle(.transcriptedSecondary)
                    Button(content.addTitle, action: onAdd)
                        .buttonStyle(.transcriptedPrimary)
                }
            }
        }
        .padding(14)
        .frame(width: Self.width, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.surface, style: .continuous)
                .fill(DesignTokens.paper)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.surface, style: .continuous)
                .stroke(DesignTokens.hairline, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Dictionary words from your AI assistant")
    }
}
