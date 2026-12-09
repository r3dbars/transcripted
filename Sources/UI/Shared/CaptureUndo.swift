// CaptureUndo.swift
// The shared grace period for reversible deletes in Meetings and Dictations.
// Callers perform the delete, then stage its reversal and optional finalizer.
// The manager owns the timers and the pages host their offers as floating toasts.

import AppKit
import Combine
import Foundation
import SwiftUI

// MARK: - Offer

/// A reversible delete awaiting the end of its grace period.
struct UndoOffer: Identifiable, Equatable, Sendable {
    let id: String
    /// e.g. `Deleted "Product review"` — see `CaptureUndoMessage.deleted(_:)`.
    let message: String
    let expiresAt: Date
}

/// Builds the deletion message shared by both capture pages.
enum CaptureUndoMessage {
    static func deleted(_ title: String) -> String {
        "Deleted \u{201C}\(title)\u{201D}"
    }
}

// MARK: - Manager

/// Owns every in-flight undo-offer across the app. One shared instance is
/// enough: callers key their own operations by an id from their own domain
/// (meeting id, dictation entry id), so Home and Dictations never collide.
@MainActor
final class CaptureUndoManager: ObservableObject {
    static let shared = CaptureUndoManager()

    /// `nonisolated` because it is a plain constant used in a default
    /// argument expression, which is evaluated outside actor isolation.
    nonisolated static let defaultGraceWindow: TimeInterval = 6

    @Published private(set) var offers: [UndoOffer] = []

    private var pending: [String: PendingUndo] = [:]
    private var expirations: [String: DispatchWorkItem] = [:]
    private var pausedRemaining: [String: TimeInterval] = [:]
    /// Off-main work making finalized deletes permanent, still running.
    private var permanentWork: [UUID: Task<Void, Never>] = [:]
    private let graceWindow: TimeInterval
    private let now: () -> Date

    init(
        graceWindow: TimeInterval = CaptureUndoManager.defaultGraceWindow,
        now: @escaping () -> Date = Date.init
    ) {
        self.graceWindow = graceWindow
        self.now = now
    }

    /// True while `id` still has a live undo offer.
    func isPending(_ id: String) -> Bool {
        pending[id] != nil
    }

    func offer(for id: String) -> UndoOffer? {
        offers.first { $0.id == id }
    }

    /// Hover freezes the remaining grace period until the pointer leaves.
    func pause(_ id: String) {
        guard pausedRemaining[id] == nil, let offer = offer(for: id) else { return }
        let remaining = offer.expiresAt.timeIntervalSince(now())
        guard remaining > 0 else {
            finalize(id)
            return
        }
        pausedRemaining[id] = remaining
        cancelExpiration(id)
    }

    func resume(_ id: String) {
        guard let index = offers.firstIndex(where: { $0.id == id }),
              let remaining = pausedRemaining.removeValue(forKey: id) else { return }
        let offer = offers[index]
        offers[index] = UndoOffer(id: id, message: offer.message, expiresAt: now().addingTimeInterval(remaining))
        scheduleExpiration(id, after: remaining)
    }

    func remainingFraction(for offer: UndoOffer, at date: Date) -> Double {
        guard graceWindow > 0 else { return 0 }
        let remaining = pausedRemaining[offer.id] ?? offer.expiresAt.timeIntervalSince(date)
        return min(1, max(0, remaining / graceWindow))
    }

    // MARK: Staged reversible actions (caller already performed the mutation)

    /// Registers an undo offer for a reversible action the caller has
    /// ALREADY performed — e.g. a lock-protected day-file rewrite done by
    /// the owner of that file's grammar (`DictationTranscriptStore`).
    /// `undoAction` must fully reverse it; `finalize` runs when the action
    /// becomes permanent. `makePermanent` is file work that finishes the
    /// delete off the main actor (removing kept audio, say); it runs first,
    /// then `finalize`, and Quit waits for it (`finishPendingForTermination`).
    @discardableResult
    func stage(
        id: String,
        message: String,
        undoAction: @escaping () -> Void,
        finalize: @escaping () -> Void = {},
        makePermanent: (@Sendable () -> Void)? = nil
    ) -> UndoOffer {
        cancelExisting(id)
        return register(id: id, message: message, revert: undoAction, finalize: finalize, makePermanent: makePermanent)
    }

    // MARK: Undo / finalize

    /// Reverses the destructive action for `id` if its grace window is
    /// still open. No-op once expired, already undone, or already
    /// finalized.
    func undo(_ id: String) {
        resolve(id) { $0.revert() }
    }

    /// Makes `id`'s destructive action permanent immediately instead of
    /// waiting for the grace window. Called automatically when the window
    /// elapses; safe to call again (or call after `undo`) — a no-op once
    /// `id` is no longer pending.
    func finalize(_ id: String) {
        resolve(id) { pendingUndo in
            guard let makePermanent = pendingUndo.makePermanent else {
                pendingUndo.finalize()
                return
            }
            let token = UUID()
            let finalize = pendingUndo.finalize
            let work = Task.detached(priority: .utility) { makePermanent() }
            permanentWork[token] = work
            Task { @MainActor [weak self] in
                await work.value
                self?.permanentWork[token] = nil
                finalize()
            }
        }
    }

    /// Quit: a delete still inside its Undo window becomes permanent now, and
    /// this returns once every delete's file work has finished, so quitting
    /// right after a delete can't leave its kept audio behind.
    func finishPendingForTermination() async {
        for id in Array(pending.keys) {
            finalize(id)
        }
        for work in Array(permanentWork.values) {
            await work.value
        }
    }

    // MARK: Private

    private struct PendingUndo {
        let revert: () -> Void
        let finalize: () -> Void
        let makePermanent: (@Sendable () -> Void)?
    }

    private func register(
        id: String,
        message: String,
        revert: @escaping () -> Void,
        finalize: @escaping () -> Void,
        makePermanent: (@Sendable () -> Void)?
    ) -> UndoOffer {
        let offer = UndoOffer(id: id, message: message, expiresAt: now().addingTimeInterval(graceWindow))
        pending[id] = PendingUndo(revert: revert, finalize: finalize, makePermanent: makePermanent)
        offers.append(offer)
        scheduleExpiration(id, after: graceWindow)
        return offer
    }

    private func scheduleExpiration(_ id: String, after interval: TimeInterval) {
        let workItem = DispatchWorkItem { [weak self] in
            self?.finalize(id)
        }
        expirations[id] = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: workItem)
    }

    private func cancelExpiration(_ id: String) {
        expirations.removeValue(forKey: id)?.cancel()
    }

    /// Finalize a superseded delete so replacing its ID cannot orphan the
    /// earlier action's bookkeeping.
    private func cancelExisting(_ id: String) {
        if pending[id] != nil {
            finalize(id)
        }
    }

    private func resolve(_ id: String, _ apply: (PendingUndo) -> Void) {
        guard let pendingUndo = pending.removeValue(forKey: id) else { return }
        cancelExpiration(id)
        pausedRemaining[id] = nil
        offers.removeAll { $0.id == id }
        apply(pendingUndo)
    }
}

// MARK: - Foundation-pure mechanics

/// Where a trashed file landed, so it can be moved back to exactly where it
/// came from.
struct TrashedFile: Equatable, Sendable {
    let originalURL: URL
    let trashedURL: URL
}

enum CaptureUndoError: LocalizedError {
    case trashDidNotReportLocation(URL)

    var errorDescription: String? {
        switch self {
        case .trashDidNotReportLocation(let url):
            return "Could not determine the Trash location for \(url.lastPathComponent)."
        }
    }
}

/// The reversible move/restore mechanics behind `HomeMeetingDeletion`'s trash/restore, kept
/// Foundation-pure (no `@MainActor`, no SwiftUI) so it is directly unit
/// testable without the grace-window bookkeeping around it.
enum CaptureTrashOperation {
    /// Moves every URL that exists on disk to the Trash, recording where
    /// each one landed. URLs that no longer exist are skipped (already gone
    /// is not a failure). On any failure partway through, moves everything already
    /// trashed back to its original location before rethrowing, so the
    /// operation is all-or-nothing.
    @discardableResult
    static func trash(_ urls: [URL], fileManager: FileManager = .default) throws -> [TrashedFile] {
        var trashed: [TrashedFile] = []
        do {
            for url in urls {
                guard fileManager.fileExists(atPath: url.path) else { continue }
                var resultingURL: NSURL?
                try fileManager.trashItem(at: url, resultingItemURL: &resultingURL)
                guard let trashedURL = resultingURL as URL? else {
                    throw CaptureUndoError.trashDidNotReportLocation(url)
                }
                trashed.append(TrashedFile(originalURL: url, trashedURL: trashedURL))
            }
        } catch {
            restore(trashed, fileManager: fileManager)
            throw error
        }
        return trashed
    }

    /// Moves every trashed file back to its original location, recreating
    /// the parent directory if something else removed it in the meantime.
    /// Best-effort: a file the user emptied from the Trash out-of-band, or a
    /// destination that has since been reoccupied, silently stays as-is —
    /// `undo`/`finalize` are not throwing calls.
    static func restore(_ trashed: [TrashedFile], fileManager: FileManager = .default) {
        for file in trashed.reversed() {
            guard fileManager.fileExists(atPath: file.trashedURL.path) else { continue }
            let parent = file.originalURL.deletingLastPathComponent()
            if !fileManager.fileExists(atPath: parent.path) {
                try? fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
            }
            try? fileManager.moveItem(at: file.trashedURL, to: file.originalURL)
        }
    }
}

// MARK: - Floating toast

/// The page's view lives inside the Settings detail scroll view. Attach the
/// toast above that viewport so scrolling and search cannot move or clip it.
struct CaptureUndoToastOverlay: NSViewRepresentable {
    let offers: [UndoOffer]
    let manager: CaptureUndoManager

    func makeNSView(context: Context) -> Anchor { Anchor() }

    func updateNSView(_ anchor: Anchor, context: Context) {
        anchor.configure(offers: offers, manager: manager)
    }

    static func dismantleNSView(_ anchor: Anchor, coordinator: ()) {
        anchor.detach()
    }

    final class Anchor: NSView {
        private var host: NSHostingView<CaptureUndoToastStack>?
        private var keyMonitor: Any?
        private var offers: [UndoOffer] = []
        private weak var manager: CaptureUndoManager?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                detach()
            } else {
                installIfNeeded()
            }
        }

        func configure(offers: [UndoOffer], manager: CaptureUndoManager) {
            guard self.offers != offers || self.manager !== manager else { return }
            self.offers = offers
            self.manager = manager
            if offers.isEmpty {
                detach()
            } else if let host {
                host.rootView = CaptureUndoToastStack(offers: offers, manager: manager)
            } else {
                installIfNeeded()
            }
        }

        private func installIfNeeded() {
            guard host == nil, !offers.isEmpty, let manager,
                  let viewport = enclosingScrollView, let container = window?.contentView else { return }
            let host = NSHostingView(rootView: CaptureUndoToastStack(offers: offers, manager: manager))
            host.sizingOptions = .intrinsicContentSize
            host.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(host, positioned: .above, relativeTo: nil)
            let preferredWidth = host.widthAnchor.constraint(equalToConstant: 480)
            preferredWidth.priority = .defaultHigh
            NSLayoutConstraint.activate([
                host.centerXAnchor.constraint(equalTo: viewport.centerXAnchor),
                host.bottomAnchor.constraint(equalTo: viewport.bottomAnchor, constant: -12),
                host.leadingAnchor.constraint(greaterThanOrEqualTo: viewport.leadingAnchor, constant: 16),
                host.trailingAnchor.constraint(lessThanOrEqualTo: viewport.trailingAnchor, constant: -16),
                preferredWidth
            ])
            self.host = host
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let handled = MainActor.assumeIsolated {
                    guard let self, let window = self.window, event.window === window,
                          event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
                          event.charactersIgnoringModifiers?.lowercased() == "z",
                          (window.firstResponder as? NSTextView)?.isEditable != true,
                          let offer = self.offers.last, let manager = self.manager,
                          manager.isPending(offer.id) else { return false }
                    // Holding the keys undoes one deletion per press.
                    if !event.isARepeat { manager.undo(offer.id) }
                    return true
                }
                return handled ? nil : event
            }
        }

        func detach() {
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
            guard let host else { return }
            let stack = host.rootView
            host.removeFromSuperview()
            self.host = nil
            // A page switch or window close can remove the host before
            // AppKit delivers the mouse-exited event.
            Task { @MainActor in
                for offer in stack.offers {
                    stack.manager.resume(offer.id)
                }
            }
        }
    }
}

private struct CaptureUndoToastStack: View {
    let offers: [UndoOffer]
    let manager: CaptureUndoManager

    var body: some View {
        VStack(spacing: 6) {
            ForEach(offers) { offer in
                CaptureUndoToast(offer: offer, manager: manager, isLatest: offer.id == offers.last?.id)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(4)
        .transcriptedRootTint()
    }
}

private struct CaptureUndoToast: View {
    let offer: UndoOffer
    let manager: CaptureUndoManager
    let isLatest: Bool
    @State private var isHovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: LibraryTokens.radiusRaised, style: .continuous)
        VStack(spacing: 4) {
            HStack(spacing: 12) {
                Text(offer.message)
                    .font(LibraryTokens.body)
                    .foregroundStyle(LibraryTokens.ink)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button { manager.undo(offer.id) } label: {
                    Text("Undo")
                        .frame(minWidth: 44, minHeight: 28)
                }
                .buttonStyle(.transcriptedSecondary)
                .controlSize(.small)
                .help(isLatest ? "Undo deletion (⌘Z)" : "Undo deletion")
                .accessibilityIdentifier("transcripted.undo-line.undo.\(offer.id)")
            }

            TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: isHovering)) { context in
                let fraction = manager.remainingFraction(for: offer, at: context.date)
                GeometryReader { geometry in
                    Capsule()
                        .fill(LibraryTokens.hairline)
                        .overlay(alignment: .leading) {
                            Capsule()
                                .fill(LibraryTokens.ink3.opacity(0.55))
                                .frame(width: geometry.size.width * fraction)
                        }
                }
            }
            .frame(height: 2)
            .accessibilityHidden(true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(shape.fill(LibraryTokens.contentBackground))
        .overlay(shape.strokeBorder(LibraryTokens.hairline, lineWidth: 1))
        .shadow(color: .black.opacity(0.16), radius: 5, y: 2)
        .contentShape(shape)
        .onHover { hovering in
            if hovering {
                manager.pause(offer.id)
            } else {
                manager.resume(offer.id)
            }
            isHovering = hovering
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.undo-line.\(offer.id)")
    }
}
