import AppKit
import SwiftUI

// Promises for outside-click collapse on the Meetings page:
// - macOS 14+ leaves NSView.clipsToBounds == false, so NSView.visibleRect spans
//   the entire clip view/window; interactiveCardRect must intersect bounds,
//   visibleRect, and contentLayoutRect so outside clicks are actually recognized.
// - Clicking margins, gutters, below the list, sidebar, or titlebar collapses;
//   clicking inside the card, dragging/moving/resizing the window, clicking
//   scrollbars/traffic lights, or interacting with popovers/menus/sheets does not.

private struct AnchorGeometryProbeView: View {
    let onAnchor: (OutsideClickAnchorView) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Color.clear
                    .frame(width: 500, height: 140)
                    .background {
                        AnchorCaptureRepresentable(onAnchor: onAnchor)
                    }
            }
            .padding(28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 900, height: 600)
    }
}

private struct AnchorCaptureRepresentable: NSViewRepresentable {
    let onAnchor: (OutsideClickAnchorView) -> Void

    func makeNSView(context: Context) -> OutsideClickAnchorView {
        let view = OutsideClickAnchorView()
        onAnchor(view)
        return view
    }

    func updateNSView(_ nsView: OutsideClickAnchorView, context: Context) {}
}

@MainActor
func testHomeMeetingOutsideClickMonitor() async {
    typealias Policy = HomeMeetingOutsideClickPolicy
    let windowFrame = CGRect(x: 100, y: 100, width: 900, height: 666)
    let fullWindowRect = CGRect(x: 0, y: 0, width: 900, height: 666)
    let contentLayoutRect = CGRect(x: 0, y: 0, width: 900, height: 600)
    let cardRect = CGRect(x: 212, y: 260, width: 620, height: 220)

    func downContext(
        wantsMonitoring: Bool = true,
        isAppActive: Bool = true,
        isHostWindowKey: Bool = true,
        isSameWindow: Bool = true,
        hasBlockingPresentation: Bool = false,
        hitProtectedControl: Bool = false,
        point: CGPoint,
        interactiveRect: CGRect = cardRect
    ) -> Policy.DownContext {
        Policy.DownContext(
            wantsMonitoring: wantsMonitoring,
            isAppActive: isAppActive,
            isHostWindowKey: isHostWindowKey,
            isSameWindow: isSameWindow,
            hasBlockingPresentation: hasBlockingPresentation,
            hitProtectedControl: hitProtectedControl,
            pointInWindow: point,
            interactiveCardRectInWindow: interactiveRect
        )
    }

    func upContext(
        wantsMonitoring: Bool = true,
        isAppActive: Bool = true,
        isHostWindowKey: Bool = true,
        isSameWindow: Bool = true,
        hasBlockingPresentation: Bool = false,
        downPoint: CGPoint,
        upPoint: CGPoint,
        downFrame: CGRect = windowFrame,
        upFrame: CGRect = windowFrame,
        interactiveRect: CGRect = cardRect
    ) -> Policy.UpContext {
        Policy.UpContext(
            wantsMonitoring: wantsMonitoring,
            isAppActive: isAppActive,
            isHostWindowKey: isHostWindowKey,
            isSameWindow: isSameWindow,
            hasBlockingPresentation: hasBlockingPresentation,
            downPointInWindow: downPoint,
            upPointInWindow: upPoint,
            downWindowFrame: downFrame,
            upWindowFrame: upFrame,
            interactiveCardRectInWindow: interactiveRect
        )
    }

    runSuite("Unclipped full-window visibleRect still narrows to the card's own bounds") {
        // On macOS 14+, clipsToBounds defaults to false so visibleRect spans
        // the whole window rather than the card.
        let rect = Policy.interactiveCardRect(
            boundsInWindow: cardRect,
            visibleRectInWindow: fullWindowRect,
            contentLayoutRect: contentLayoutRect
        )
        assertEqual(rect, cardRect, "interactive rect must match the card bounds, not the enclosing window")
    }

    runSuite("A card scrolled behind the transparent titlebar clips to contentLayoutRect") {
        let scrolledCard = CGRect(x: 212, y: 520, width: 620, height: 180)
        let rect = Policy.interactiveCardRect(
            boundsInWindow: scrolledCard,
            visibleRectInWindow: fullWindowRect,
            contentLayoutRect: contentLayoutRect
        )
        assertEqual(
            rect,
            CGRect(x: 212, y: 520, width: 620, height: 80),
            "portion above contentLayoutRect.maxY belongs to the titlebar, not the card"
        )
        assertTrue(
            Policy.shouldTrackMouseDown(downContext(point: CGPoint(x: 400, y: 630), interactiveRect: rect)),
            "clicking the titlebar above a scrolled card still counts as outside"
        )
        assertFalse(
            Policy.shouldTrackMouseDown(downContext(point: CGPoint(x: 400, y: 560), interactiveRect: rect)),
            "clicking the visible slice of the scrolled card stays inside"
        )
    }

    runSuite("A card scrolled completely out of view leaves every window click outside") {
        let offscreenCard = CGRect(x: 212, y: 900, width: 620, height: 220)
        let rect = Policy.interactiveCardRect(
            boundsInWindow: offscreenCard,
            visibleRectInWindow: fullWindowRect,
            contentLayoutRect: contentLayoutRect
        )
        assertTrue(rect.isNull, "offscreen card has no interactive rect")
        assertTrue(
            Policy.shouldTrackMouseDown(downContext(point: CGPoint(x: 400, y: 300), interactiveRect: rect)),
            "clicking in the visible window collapses an offscreen expanded card"
        )
    }

    runSuite("Clicks outside the card track; clicks inside or on protected/modal surfaces do not") {
        let outsidePoints: [(String, CGPoint)] = [
            ("sidebar whitespace", CGPoint(x: 80, y: 300)),
            ("left margin", CGPoint(x: 196, y: 350)),
            ("right gutter", CGPoint(x: 860, y: 350)),
            ("below the list", CGPoint(x: 450, y: 120)),
            ("above the card (header/day header)", CGPoint(x: 450, y: 540)),
            ("transparent titlebar", CGPoint(x: 450, y: 630)),
        ]
        for (label, point) in outsidePoints {
            assertTrue(
                Policy.shouldTrackMouseDown(downContext(point: point)),
                "click on \(label) should track for outside collapse"
            )
        }

        assertFalse(
            Policy.shouldTrackMouseDown(downContext(point: CGPoint(x: 450, y: 350))),
            "click inside the expanded card must never start outside collapse"
        )
        assertFalse(
            Policy.shouldTrackMouseDown(downContext(wantsMonitoring: false, point: CGPoint(x: 80, y: 300))),
            "inactive monitor ignores outside clicks"
        )
        assertFalse(
            Policy.shouldTrackMouseDown(downContext(isAppActive: false, point: CGPoint(x: 80, y: 300))),
            "activating click from another app must not collapse"
        )
        assertFalse(
            Policy.shouldTrackMouseDown(downContext(isHostWindowKey: false, point: CGPoint(x: 80, y: 300))),
            "non-key window click must not collapse"
        )
        assertFalse(
            Policy.shouldTrackMouseDown(downContext(isSameWindow: false, point: CGPoint(x: 80, y: 300))),
            "click in another window (such as a popover or menu) must not collapse"
        )
        assertFalse(
            Policy.shouldTrackMouseDown(downContext(hasBlockingPresentation: true, point: CGPoint(x: 80, y: 300))),
            "click while a popover, menu, sheet, or modal is open must not collapse"
        )
        assertFalse(
            Policy.shouldTrackMouseDown(downContext(hitProtectedControl: true, point: CGPoint(x: 80, y: 300))),
            "click on a scrollbar or traffic-light button must not collapse"
        )
    }

    runSuite("Release collapses on clicks and ignores drags, window moves/resizes, and blocking UI") {
        let outside = CGPoint(x: 860, y: 350)
        assertTrue(
            Policy.shouldCollapseOnRelease(upContext(downPoint: outside, upPoint: outside)),
            "clean click outside collapses"
        )
        assertTrue(
            Policy.shouldCollapseOnRelease(upContext(downPoint: outside, upPoint: CGPoint(x: outside.x + 5, y: outside.y - 4))),
            "small trackpad wobble within drag threshold still collapses"
        )
        assertFalse(
            Policy.shouldCollapseOnRelease(upContext(downPoint: outside, upPoint: CGPoint(x: outside.x + 12, y: outside.y))),
            "pointer drag past threshold does not collapse"
        )
        var tracker = Policy.GestureExcursionTracker(downPointInWindow: outside, downWindowFrame: windowFrame)
        assertFalse(
            tracker.recordSample(pointInWindow: CGPoint(x: outside.x + 5, y: outside.y - 4), windowFrame: windowFrame),
            "tracker allows small trackpad wobble"
        )
        assertTrue(
            tracker.recordSample(pointInWindow: CGPoint(x: outside.x + 28, y: outside.y), windowFrame: windowFrame),
            "tracker detects mid-gesture excursion past threshold"
        )
        assertTrue(
            tracker.recordSample(pointInWindow: CGPoint(x: outside.x + 1, y: outside.y), windowFrame: windowFrame),
            "returning near start does not clear recorded drag excursion"
        )
        var outAndBack = upContext(downPoint: outside, upPoint: CGPoint(x: outside.x + 1, y: outside.y))
        outAndBack.exceededDragThreshold = tracker.exceededThreshold
        assertFalse(
            Policy.shouldCollapseOnRelease(outAndBack),
            "out-and-back drag that exceeded threshold mid-gesture does not collapse"
        )

        var frameTracker = Policy.GestureExcursionTracker(downPointInWindow: outside, downWindowFrame: windowFrame)
        assertTrue(
            frameTracker.recordSample(pointInWindow: outside, windowFrame: windowFrame.offsetBy(dx: 20, dy: 0)),
            "tracker detects mid-gesture window move even if dragged back later"
        )
        assertTrue(
            frameTracker.recordSample(pointInWindow: outside, windowFrame: windowFrame),
            "returning window to start frame preserves recorded move excursion"
        )
        assertFalse(
            Policy.shouldCollapseOnRelease(upContext(
                downPoint: CGPoint(x: 450, y: 630),
                upPoint: CGPoint(x: 450, y: 630),
                downFrame: windowFrame,
                upFrame: windowFrame.offsetBy(dx: 24, dy: 0)
            )),
            "dragging the window by its titlebar does not collapse"
        )
        assertFalse(
            Policy.shouldCollapseOnRelease(upContext(
                downPoint: CGPoint(x: 898, y: 300),
                upPoint: CGPoint(x: 898, y: 300),
                downFrame: windowFrame,
                upFrame: CGRect(x: 100, y: 100, width: 940, height: 666)
            )),
            "resizing the window does not collapse"
        )
        assertFalse(
            Policy.shouldCollapseOnRelease(upContext(
                downPoint: CGPoint(x: 208, y: 350),
                upPoint: CGPoint(x: 215, y: 350)
            )),
            "release that ends inside the expanded card does not collapse"
        )
        assertFalse(
            Policy.shouldCollapseOnRelease(upContext(
                hasBlockingPresentation: true,
                downPoint: outside,
                upPoint: outside
            )),
            "blocking presentation opened before release cancels collapse"
        )
    }

    runSuite("OutsideClickAnchorView resolves only its card bounds inside an unclipped ScrollView") {
        _ = NSApplication.shared
        var capturedAnchor: OutsideClickAnchorView?
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titlebarAppearsTransparent = true
        window.toolbar = NSToolbar()
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AnchorGeometryProbeView { capturedAnchor = $0 })
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        defer { window.close() }

        guard let anchor = capturedAnchor else {
            assertTrue(false, "expected OutsideClickAnchorView to mount")
            return
        }

        let interactive = anchor.interactiveCardRect(in: window)
        assertFalse(interactive.isNull, "mounted card should have a non-null interactive rect")
        assertTrue(
            abs(interactive.width - 500) <= 2 && abs(interactive.height - 140) <= 2,
            "interactive rect should match the 500x140 card, not the full window (got \(interactive))"
        )
        assertFalse(
            interactive.contains(CGPoint(x: 10, y: interactive.midY)),
            "left margin outside the card must not be inside interactiveCardRect"
        )
        assertFalse(
            interactive.contains(CGPoint(x: 820, y: interactive.midY)),
            "right gutter outside the card must not be inside interactiveCardRect"
        )
        assertFalse(
            interactive.contains(CGPoint(x: interactive.midX, y: 40)),
            "empty space below the card must not be inside interactiveCardRect"
        )
        assertTrue(
            interactive.contains(CGPoint(x: interactive.midX, y: interactive.midY)),
            "center of the card must remain inside interactiveCardRect"
        )
    }
}
