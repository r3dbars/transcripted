import AppKit
import SwiftUI

/// Pure geometry and event-decision rules for collapsing an expanded Meetings
/// card when the user clicks outside it in the same window.
enum HomeMeetingOutsideClickPolicy {
    /// Maximum pointer travel (in points) between mouse-down and mouse-up that
    /// still counts as a click rather than a drag or text selection.
    static let maxClickDragDistance: CGFloat = 8

    /// Maximum window frame delta (in points) before a mouse sequence counts as
    /// a window move or resize rather than a click.
    static let maxWindowFrameDelta: CGFloat = 1

    struct DownContext: Equatable {
        let wantsMonitoring: Bool
        let isAppActive: Bool
        let isHostWindowKey: Bool
        let isSameWindow: Bool
        let hasBlockingPresentation: Bool
        let hitProtectedControl: Bool
        let pointInWindow: CGPoint
        let interactiveCardRectInWindow: CGRect
    }

    struct UpContext: Equatable {
        let wantsMonitoring: Bool
        let isAppActive: Bool
        let isHostWindowKey: Bool
        let isSameWindow: Bool
        let hasBlockingPresentation: Bool
        let downPointInWindow: CGPoint
        let upPointInWindow: CGPoint
        let downWindowFrame: CGRect
        let upWindowFrame: CGRect
        let interactiveCardRectInWindow: CGRect
        var exceededDragThreshold: Bool = false
    }

    static func exceedsClickDragDistance(from start: CGPoint, to end: CGPoint) -> Bool {
        hypot(end.x - start.x, end.y - start.y) > maxClickDragDistance
    }

    static func windowFrameChanged(from start: CGRect, to end: CGRect) -> Bool {
        let originDelta = hypot(end.origin.x - start.origin.x, end.origin.y - start.origin.y)
        let sizeDelta = hypot(end.size.width - start.size.width, end.size.height - start.size.height)
        return originDelta > maxWindowFrameDelta || sizeDelta > maxWindowFrameDelta
    }

    /// Stateful excursion tracker shared by `.leftMouseDragged` monitoring and
    /// the `.eventTracking` fallback sampler for native AppKit controls.
    struct GestureExcursionTracker: Equatable {
        let downPointInWindow: CGPoint
        let downWindowFrame: CGRect
        private(set) var exceededThreshold = false

        mutating func recordSample(pointInWindow: CGPoint, windowFrame: CGRect) -> Bool {
            if exceededThreshold { return true }
            if HomeMeetingOutsideClickPolicy.exceedsClickDragDistance(from: downPointInWindow, to: pointInWindow)
                || HomeMeetingOutsideClickPolicy.windowFrameChanged(from: downWindowFrame, to: windowFrame) {
                exceededThreshold = true
            }
            return exceededThreshold
        }
    }

    /// Computes the window-space rect belonging to the expanded card.
    ///
    /// On macOS 14+, `NSView.clipsToBounds` defaults to `false`, so
    /// `NSView.visibleRect` returns the enclosing clip view's entire rect
    /// (often the full window) instead of clipping to `bounds`. Intersecting
    /// `bounds` with `visibleRect` recovers the card's actual visible slice in
    /// the scroll viewport, and intersecting with `contentLayoutRect` keeps a
    /// card scrolled under the transparent `.fullSizeContentView` titlebar from
    /// swallowing titlebar clicks.
    static func interactiveCardRect(
        boundsInWindow: CGRect,
        visibleRectInWindow: CGRect,
        contentLayoutRect: CGRect
    ) -> CGRect {
        guard !boundsInWindow.isNull, !boundsInWindow.isEmpty,
              !visibleRectInWindow.isNull, !visibleRectInWindow.isEmpty else {
            return .null
        }
        let clippedToScroll = boundsInWindow.intersection(visibleRectInWindow)
        guard !clippedToScroll.isNull, !clippedToScroll.isEmpty else { return .null }
        let clippedToContent = clippedToScroll.intersection(contentLayoutRect)
        guard !clippedToContent.isNull, !clippedToContent.isEmpty else { return .null }
        return clippedToContent
    }

    static func shouldTrackMouseDown(_ context: DownContext) -> Bool {
        guard context.wantsMonitoring,
              context.isAppActive,
              context.isHostWindowKey,
              context.isSameWindow,
              !context.hasBlockingPresentation,
              !context.hitProtectedControl else {
            return false
        }
        return !containsPoint(context.interactiveCardRectInWindow, context.pointInWindow)
    }

    static func shouldCollapseOnRelease(_ context: UpContext) -> Bool {
        guard context.wantsMonitoring,
              context.isAppActive,
              context.isHostWindowKey,
              context.isSameWindow,
              !context.hasBlockingPresentation else {
            return false
        }
        guard !context.exceededDragThreshold else { return false }
        guard !windowFrameChanged(from: context.downWindowFrame, to: context.upWindowFrame) else {
            return false
        }
        guard !exceedsClickDragDistance(from: context.downPointInWindow, to: context.upPointInWindow) else {
            return false
        }
        return !containsPoint(context.interactiveCardRectInWindow, context.upPointInWindow)
    }

    private static func containsPoint(_ rect: CGRect, _ point: CGPoint) -> Bool {
        guard !rect.isNull, !rect.isEmpty else { return false }
        return rect.contains(point)
    }
}

/// Watches for clicks outside an expanded Meetings card in the same window
/// (margins, right gutter, gaps between cards, below the list, day headers,
/// sidebar whitespace, and non-drag titlebar clicks) without adding any
/// hit-testing view over the card or competing with controls inside it.
///
/// Ignores activating clicks when bringing the app/window back from another
/// app, ignores drags, window moves/resizes, scrollbar and traffic-light
/// clicks, ignores clicks while a sheet, modal, menu, or popover is open (or
/// being dismissed), and defers collapse by one runloop tick after mouse-up so
/// clicking another meeting card still opens that card cleanly.
struct HomeMeetingOutsideClickMonitor: NSViewRepresentable {
    let isActive: Bool
    let onOutsideClick: () -> Void

    func makeNSView(context: Context) -> OutsideClickAnchorView {
        let view = OutsideClickAnchorView()
        view.onOutsideClick = onOutsideClick
        view.setMonitoring(isActive)
        return view
    }

    func updateNSView(_ view: OutsideClickAnchorView, context: Context) {
        view.onOutsideClick = onOutsideClick
        view.setMonitoring(isActive)
    }

    static func dismantleNSView(_ view: OutsideClickAnchorView, coordinator: ()) {
        view.setMonitoring(false)
    }
}

@MainActor
final class OutsideClickAnchorView: NSView {
    private struct PendingClick {
        let id: UInt64
        var tracker: HomeMeetingOutsideClickPolicy.GestureExcursionTracker
    }

    var onOutsideClick: (() -> Void)?

    nonisolated(unsafe) private var downMonitor: Any?
    nonisolated(unsafe) private var dragMonitor: Any?
    nonisolated(unsafe) private var upMonitor: Any?
    nonisolated(unsafe) private var notificationObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var trackingExcursionTimer: Timer?
    private var pendingClick: PendingClick?
    private var nextClickID: UInt64 = 0
    private var wantsMonitoring = false
    private var isMenuTracking = false
    private var menuClosedOnCurrentTurn = false
    private var popoverClosedOnCurrentTurn = false

    deinit {
        trackingExcursionTimer?.invalidate()
        if let downMonitor {
            NSEvent.removeMonitor(downMonitor)
        }
        if let dragMonitor {
            NSEvent.removeMonitor(dragMonitor)
        }
        if let upMonitor {
            NSEvent.removeMonitor(upMonitor)
        }
        let center = NotificationCenter.default
        for observer in notificationObservers {
            center.removeObserver(observer)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setMonitoring(_ active: Bool) {
        wantsMonitoring = active
        syncMonitors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncMonitors()
    }

    /// Exposed internally for geometry tests against real `NSScrollView` /
    /// `NSWindow` hierarchies.
    func interactiveCardRect(in hostWindow: NSWindow) -> CGRect {
        let boundsInWindow = convert(bounds, to: nil)
        let visibleInWindow = visibleRect.isEmpty ? .null : convert(visibleRect, to: nil)
        return HomeMeetingOutsideClickPolicy.interactiveCardRect(
            boundsInWindow: boundsInWindow,
            visibleRectInWindow: visibleInWindow,
            contentLayoutRect: hostWindow.contentLayoutRect
        )
    }

    private func syncMonitors() {
        if wantsMonitoring && window != nil {
            installMonitors()
        } else {
            removeMonitors()
        }
    }

    private func installMonitors() {
        guard downMonitor == nil else { return }
        downMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            self?.handleMouseDown(event)
            return event
        }
        dragMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDragged) { [weak self] event in
            self?.handleMouseDragged(event)
            return event
        }
        upMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
            self?.handleMouseUp(event)
            return event
        }

        // Deliver AppKit main-thread notifications synchronously (`queue: nil`)
        // so same-turn dismissal flags update before the local mouse monitor
        // inspects the dismissing click.
        let center = NotificationCenter.default
        notificationObservers = [
            center.addObserver(forName: NSPopover.willCloseNotification, object: nil, queue: nil) { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated { self?.notePopoverClosing() }
                } else {
                    Task { @MainActor [weak self] in self?.notePopoverClosing() }
                }
            },
            center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.isMenuTracking = true
                        self?.pendingClick = nil
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.isMenuTracking = true
                        self?.pendingClick = nil
                    }
                }
            },
            center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: nil) { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated { self?.noteMenuEnded() }
                } else {
                    Task { @MainActor [weak self] in self?.noteMenuEnded() }
                }
            },
        ]
    }

    private func removeMonitors() {
        if let downMonitor {
            NSEvent.removeMonitor(downMonitor)
            self.downMonitor = nil
        }
        if let dragMonitor {
            NSEvent.removeMonitor(dragMonitor)
            self.dragMonitor = nil
        }
        if let upMonitor {
            NSEvent.removeMonitor(upMonitor)
            self.upMonitor = nil
        }
        let center = NotificationCenter.default
        for observer in notificationObservers {
            center.removeObserver(observer)
        }
        notificationObservers.removeAll()
        clearPendingClick()
        isMenuTracking = false
        menuClosedOnCurrentTurn = false
        popoverClosedOnCurrentTurn = false
    }

    private func clearPendingClick() {
        pendingClick = nil
        trackingExcursionTimer?.invalidate()
        trackingExcursionTimer = nil
    }

    private func startTrackingExcursionSampler(for clickID: UInt64) {
        trackingExcursionTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sampleSynchronousTrackingExcursion(clickID: clickID)
            }
        }
        RunLoop.main.add(timer, forMode: .eventTracking)
        RunLoop.main.add(timer, forMode: .common)
        trackingExcursionTimer = timer
    }

    private func sampleSynchronousTrackingExcursion(clickID: UInt64) {
        guard var click = pendingClick, click.id == clickID, let hostWindow = window else {
            trackingExcursionTimer?.invalidate()
            trackingExcursionTimer = nil
            return
        }
        let pointInWindow = hostWindow.convertPoint(fromScreen: NSEvent.mouseLocation)
        if click.tracker.recordSample(pointInWindow: pointInWindow, windowFrame: hostWindow.frame) {
            clearPendingClick()
            return
        }
        pendingClick = click
        if (NSEvent.pressedMouseButtons & 1) == 0 {
            trackingExcursionTimer?.invalidate()
            trackingExcursionTimer = nil
        }
    }

    private func notePopoverClosing() {
        popoverClosedOnCurrentTurn = true
        clearPendingClick()
        DispatchQueue.main.async { [weak self] in
            self?.popoverClosedOnCurrentTurn = false
        }
    }

    private func noteMenuEnded() {
        isMenuTracking = false
        menuClosedOnCurrentTurn = true
        clearPendingClick()
        DispatchQueue.main.async { [weak self] in
            self?.menuClosedOnCurrentTurn = false
        }
    }

    private func handleMouseDown(_ event: NSEvent) {
        clearPendingClick()
        guard let hostWindow = window else { return }

        let context = HomeMeetingOutsideClickPolicy.DownContext(
            wantsMonitoring: wantsMonitoring,
            isAppActive: NSApp.isActive,
            isHostWindowKey: hostWindow.isKeyWindow,
            isSameWindow: event.window === hostWindow,
            hasBlockingPresentation: hasBlockingPresentation(in: hostWindow),
            hitProtectedControl: Self.isProtectedControl(at: event.locationInWindow, in: hostWindow),
            pointInWindow: event.locationInWindow,
            interactiveCardRectInWindow: interactiveCardRect(in: hostWindow)
        )
        guard HomeMeetingOutsideClickPolicy.shouldTrackMouseDown(context) else { return }

        nextClickID &+= 1
        let clickID = nextClickID
        pendingClick = PendingClick(
            id: clickID,
            tracker: HomeMeetingOutsideClickPolicy.GestureExcursionTracker(
                downPointInWindow: event.locationInWindow,
                downWindowFrame: hostWindow.frame
            )
        )

        // AppKit's titlebar drag loop (`NSThemeFrame`/`NSTitlebarView`) and
        // native `NSControl`/`NSTextView` trackers consume drag and release
        // events inside `window.nextEvent(matching:)`, bypassing local monitors.
        // Sample pointer/frame excursion in `.eventTracking` mode while the
        // loop runs, then verify release once `mouseDown` returns.
        if Self.usesSynchronousMouseTracking(at: event.locationInWindow, in: hostWindow) {
            startTrackingExcursionSampler(for: clickID)
            DispatchQueue.main.async { [weak self] in
                self?.checkTrackingLoopFallback(clickID: clickID)
            }
        }
    }

    private func handleMouseDragged(_ event: NSEvent) {
        guard var click = pendingClick else { return }
        guard let hostWindow = window, event.window === hostWindow else {
            clearPendingClick()
            return
        }
        if click.tracker.recordSample(pointInWindow: event.locationInWindow, windowFrame: hostWindow.frame) {
            clearPendingClick()
        } else {
            pendingClick = click
        }
    }

    private func handleMouseUp(_ event: NSEvent) {
        guard let click = pendingClick else { return }
        clearPendingClick()
        guard let hostWindow = window else { return }

        let context = HomeMeetingOutsideClickPolicy.UpContext(
            wantsMonitoring: wantsMonitoring,
            isAppActive: NSApp.isActive,
            isHostWindowKey: hostWindow.isKeyWindow,
            isSameWindow: event.window === hostWindow,
            hasBlockingPresentation: hasBlockingPresentation(in: hostWindow),
            downPointInWindow: click.tracker.downPointInWindow,
            upPointInWindow: event.locationInWindow,
            downWindowFrame: click.tracker.downWindowFrame,
            upWindowFrame: hostWindow.frame,
            interactiveCardRectInWindow: interactiveCardRect(in: hostWindow),
            exceededDragThreshold: click.tracker.exceededThreshold
        )
        guard HomeMeetingOutsideClickPolicy.shouldCollapseOnRelease(context) else { return }

        // Defer one tick so a Button click on another meeting card runs first
        // and replaces the open card before we decide whether to collapse.
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.wantsMonitoring,
                  let hostWindow = self.window,
                  !self.hasBlockingPresentation(in: hostWindow) else { return }
            self.onOutsideClick?()
        }
    }

    private func checkTrackingLoopFallback(clickID: UInt64) {
        guard let click = pendingClick, click.id == clickID else { return }
        guard (NSEvent.pressedMouseButtons & 1) == 0 else { return }
        // If a real `.leftMouseUp` is already queued, let `upMonitor` handle it.
        if NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: false) != nil {
            return
        }
        clearPendingClick()
        guard let hostWindow = window else { return }

        let upPointInWindow = hostWindow.convertPoint(fromScreen: NSEvent.mouseLocation)
        let context = HomeMeetingOutsideClickPolicy.UpContext(
            wantsMonitoring: wantsMonitoring,
            isAppActive: NSApp.isActive,
            isHostWindowKey: hostWindow.isKeyWindow,
            isSameWindow: true,
            hasBlockingPresentation: hasBlockingPresentation(in: hostWindow),
            downPointInWindow: click.tracker.downPointInWindow,
            upPointInWindow: upPointInWindow,
            downWindowFrame: click.tracker.downWindowFrame,
            upWindowFrame: hostWindow.frame,
            interactiveCardRectInWindow: interactiveCardRect(in: hostWindow),
            exceededDragThreshold: click.tracker.exceededThreshold
        )
        guard HomeMeetingOutsideClickPolicy.shouldCollapseOnRelease(context) else { return }
        onOutsideClick?()
    }

    private func hasBlockingPresentation(in hostWindow: NSWindow) -> Bool {
        if isMenuTracking || menuClosedOnCurrentTurn || popoverClosedOnCurrentTurn {
            return true
        }
        if hostWindow.attachedSheet != nil || NSApp.modalWindow != nil {
            return true
        }
        return Self.hasVisibleChildPopover(in: hostWindow)
    }

    private static func hasVisibleChildPopover(in hostWindow: NSWindow) -> Bool {
        guard let children = hostWindow.childWindows, !children.isEmpty else { return false }
        return children.contains { child in
            guard child.isVisible, !child.ignoresMouseEvents, child.alphaValue > 0.01 else {
                return false
            }
            let className = NSStringFromClass(type(of: child))
            return className.localizedCaseInsensitiveContains("Popover") || child is NSPanel
        }
    }

    private static func isProtectedControl(at pointInWindow: NSPoint, in hostWindow: NSWindow) -> Bool {
        for buttonKind: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            if let button = hostWindow.standardWindowButton(buttonKind),
               !button.isHidden,
               button.convert(button.bounds, to: nil).contains(pointInWindow) {
                return true
            }
        }
        if let hit = hitTestContentView(at: pointInWindow, in: hostWindow),
           isInsideScroller(hit) {
            return true
        }
        return false
    }

    private static func usesSynchronousMouseTracking(at pointInWindow: NSPoint, in hostWindow: NSWindow) -> Bool {
        if pointInWindow.y > hostWindow.contentLayoutRect.maxY {
            return true
        }
        guard let hit = hitTestContentView(at: pointInWindow, in: hostWindow) else { return false }
        var cursor: NSView? = hit
        while let current = cursor {
            if current is NSControl || current is NSTextView {
                return true
            }
            cursor = current.superview
        }
        return false
    }

    private static func hitTestContentView(at pointInWindow: NSPoint, in hostWindow: NSWindow) -> NSView? {
        guard let contentView = hostWindow.contentView else { return nil }
        let hitPoint = contentView.superview?.convert(pointInWindow, from: nil) ?? pointInWindow
        return contentView.hitTest(hitPoint)
    }

    private static func isInsideScroller(_ view: NSView) -> Bool {
        var cursor: NSView? = view
        while let current = cursor {
            if current is NSScroller { return true }
            cursor = current.superview
        }
        return false
    }
}
