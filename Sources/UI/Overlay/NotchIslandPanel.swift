// NotchIslandPanel.swift
// The borderless, non-activating panel the notch island draws in. It sits
// above the menu bar (so the island can grow out of the notch) and never
// takes keyboard focus from the app being dictated into. It stays one size
// while the island is up; NotchIslandController lets clicks through it
// everywhere except over the island itself.

import AppKit

final class NotchIslandPanel: NSPanel {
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
            defer: true
        )
        // Set before the level: turning floating on resets the level to
        // .floating, which sits under the menu bar.
        self.isFloatingPanel = true
        // Above the menu bar (and the status items beside the notch), below
        // open menus.
        self.level = .statusBar
        self.becomesKeyOnlyIfNeeded = true
        self.backgroundColor = .clear
        self.isOpaque = false
        self.hasShadow = false
        self.titlebarAppearsTransparent = true
        self.titleVisibility = .hidden
        self.isMovableByWindowBackground = false
        // Let Mission Control hide the panel during its transition so the
        // full-screen app can reclaim its menu bar and title bar on return.
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        // Window tabbing pulls in AppKit's Sidecar "Move to iPad" menu items
        // (Sentry APPLE-MACOS-3K). The island is not a document window.
        self.tabbingMode = .disallowed
        self.acceptsMouseMovedEvents = true
        self.animationBehavior = .none
        // Exclude the island from screen capture / screen sharing, like the
        // other overlays: a shared screen must not broadcast live dictation.
        self.sharingType = .none
    }

    /// On only while the island asks who was on a call and someone clicks a
    /// name box to type. The island otherwise never takes keyboard focus
    /// from the app being dictated into.
    var acceptsKeyForTyping = false

    override var canBecomeKey: Bool { acceptsKeyForTyping }
    override var canBecomeMain: Bool { false }

    /// Hidden from screen sharing and screenshots unless the person turned on
    /// Show island in screen sharing. The controller calls this before each
    /// show, so the switch applies at once.
    func applyScreenSharingPreference(userDefaults: UserDefaults = .standard) {
        let wanted: NSWindow.SharingType = NotchIslandPreferences.visibleInScreenSharing(userDefaults: userDefaults) ? .readOnly : .none
        // Called on every render; skip the window-server round trip when
        // nothing changed.
        if sharingType != wanted { sharingType = wanted }
    }

    /// Applies the switch as soon as it changes, so turning it off hides an
    /// island already on screen even when nothing re-renders. The caller
    /// keeps the token and removes it.
    func observeScreenSharingPreference(userDefaults: UserDefaults = .standard) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: userDefaults, queue: .main
        ) { [weak self] notification in
            // The defaults come back as the notification's object rather
            // than captured, since UserDefaults isn't Sendable.
            guard let changed = notification.object as? UserDefaults else { return }
            MainActor.assumeIsolated { self?.applyScreenSharingPreference(userDefaults: changed) }
        }
    }

    /// AppKit keeps windows out of the menu bar; the island belongs there.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}


/// Tracks the foreground app while the non-activating panel borrows its keyboard.
@MainActor
final class NotchIslandKeyboardFocus {
    private var returnApp: NSRunningApplication?
    private var returnTask: Task<Void, Never>?
    private var isReturning = false

    func takeKeyboard(_ panel: NotchIslandPanel?) {
        guard let panel, panel.acceptsKeyForTyping, !isReturning else { return }
        cancelPendingReturn()
        if !panel.isKeyWindow { returnApp = Self.frontmostOtherApp() }
        panel.makeKey()
    }

    func cancelPendingReturn() {
        returnTask?.cancel()
        returnTask = nil
    }

    func scheduleReturn(_ panel: NotchIslandPanel?, shouldReturn: @escaping @MainActor () -> Bool) {
        guard let panel, panel.isKeyWindow, !isReturning else { return }
        cancelPendingReturn()
        // Submit can advance directly to the next field, which cancels this.
        returnTask = Task { @MainActor [weak self, weak panel] in
            guard !Task.isCancelled, shouldReturn() else { return }
            self?.returnKeyboardIfHeld(panel)
        }
    }

    /// Release the WindowServer's key focus by briefly ordering the panel out.
    func returnKeyboardIfHeld(_ panel: NotchIslandPanel?) {
        guard !isReturning else { return }
        cancelPendingReturn()
        defer { returnApp = nil }
        guard let panel, panel.isKeyWindow else { return }
        isReturning = true
        defer { isReturning = false }
        let app = returnApp ?? Self.frontmostOtherApp()
        panel.makeFirstResponder(nil)
        let acceptsKey = panel.acceptsKeyForTyping
        panel.acceptsKeyForTyping = false
        if panel.isVisible {
            panel.orderOut(nil)
            panel.orderFrontRegardless()
        }
        panel.acceptsKeyForTyping = acceptsKey
        if let app, !app.isTerminated { app.activate(options: []) }
    }

    static func frontmostOtherApp() -> NSRunningApplication? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        return app
    }
}
