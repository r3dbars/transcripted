import AppKit
import SwiftUI

// Promises for the main window's content host: while the window is closed,
// its SwiftUI root is out of the window, so the window's layout and display
// passes do no SwiftUI work; putting it back keeps the root's state and lets
// it render again. (Sentry APPLE-MACOS-3K: a kept, closed window re-rendered
// its whole SwiftUI root on every change, and idle sessions hung there.)

@MainActor
private final class ContentHostTicker: ObservableObject {
    @Published var value = 0
}

@MainActor
private final class ContentHostProbe {
    var bodyRuns = 0
    var lastLocal = -1
    var appears = 0
    var disappears = 0
}

private struct ContentHostProbeView: View {
    @ObservedObject var ticker: ContentHostTicker
    let probe: ContentHostProbe
    @State private var local = 0

    var body: some View {
        probe.bodyRuns += 1
        probe.lastLocal = local
        return Text("value \(ticker.value) local \(local)")
            .frame(width: 320, height: 200)
            .onAppear {
                probe.appears += 1
                if local == 0 { local = 7 }
            }
            .onDisappear { probe.disappears += 1 }
    }
}

// Not async: spinning the run loop from an async context is an error in
// Swift 6 mode.
@MainActor
private func spinContentHostRunLoop(_ window: NSWindow) {
    window.layoutIfNeeded()
    window.displayIfNeeded()
    RunLoop.main.run(mode: .default, before: Date())
}

@MainActor
private func pumpContentHost(_ window: NSWindow) async {
    for _ in 0..<6 {
        spinContentHostRunLoop(window)
        await Task.yield()
    }
}

@MainActor
private func makeContentHostWindow(_ host: SettingsWindowContentHost) -> NSWindow {
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
        styleMask: [.titled, .closable],
        backing: .buffered,
        defer: false
    )
    window.isReleasedWhenClosed = false
    window.contentViewController = host
    // Start inside the visible screen so orderFront does not re-constrain
    // an edge-aligned test window on the second presentation.
    window.center()
    return window
}

@MainActor
func testSettingsWindowContentHost() async {
    await runSuite("A closed main window does no SwiftUI work and reopens with its state") {
        _ = NSApplication.shared
        let ticker = ContentHostTicker()
        let probe = ContentHostProbe()
        let hosting = NSHostingController(rootView: ContentHostProbeView(ticker: ticker, probe: probe))
        let host = SettingsWindowContentHost(content: hosting)
        let window = makeContentHostWindow(host)
        window.orderFrontRegardless()
        await pumpContentHost(window)

        assertTrue(host.isContentAttached, "the root starts in the window")
        assertEqual(probe.appears, 1, "the root appeared once")
        assertTrue(hosting.view.window === window, "the SwiftUI view is in the window")
        assertEqual(probe.lastLocal, 7, "the root rendered its own state")

        // Control: an attached root renders a change.
        let beforeChange = probe.bodyRuns
        ticker.value += 1
        await pumpContentHost(window)
        assertTrue(probe.bodyRuns > beforeChange, "an attached root renders a published change")

        window.orderOut(nil)
        host.detachContent()
        let frameWhileClosed = window.frame
        assertFalse(host.isContentAttached, "a closed window's root is out of the window")
        assertTrue(hosting.view.window == nil, "the SwiftUI view has no window while closed")
        await pumpContentHost(window)
        assertEqual(probe.disappears, 1, "taking the root out runs its onDisappear (pages gate theirs on isWindowOpen)")

        let closedRuns = probe.bodyRuns
        for _ in 0..<5 {
            ticker.value += 1
            await pumpContentHost(window)
        }
        assertEqual(probe.bodyRuns, closedRuns, "published changes while closed run no SwiftUI body")

        host.detachContent()
        assertFalse(host.isContentAttached, "detaching twice is harmless")

        host.attachContent()
        host.attachContent()
        window.orderFrontRegardless()
        await pumpContentHost(window)
        assertTrue(host.isContentAttached, "the root is back before the window shows")
        assertEqual(host.view.subviews.count, 1, "attaching twice adds the root once")
        assertTrue(hosting.view.window === window, "the SwiftUI view is back in the window")
        assertTrue(probe.bodyRuns > closedRuns, "the reopened root renders what changed while closed")
        assertEqual(probe.lastLocal, 7, "the root's @State survives the close")
        assertEqual(probe.appears, 2, "putting the root back runs its onAppear again")
        assertEqual(window.frame, frameWhileClosed, "taking the root out and back leaves the window frame alone")
        assertEqual(hosting.view.frame.size, host.view.bounds.size, "the root fills the window again")

        window.close()
    }

    await runSuite("A close takes the root out only once the window is off screen, and a reopen first cancels it") {
        _ = NSApplication.shared
        let hosting = NSHostingController(rootView: Text("main window").frame(width: 320, height: 200))
        let host = SettingsWindowContentHost(content: hosting)
        let window = makeContentHostWindow(host)
        window.orderFrontRegardless()
        await pumpContentHost(window)

        // Closing from full screen (or mid close animation): still on screen.
        host.windowWillClose()
        assertTrue(window.isVisible, "fixture: the window is still up when the close reports in")
        assertTrue(host.isContentAttached, "a window still on screen keeps its root")
        host.detachIfHidden()
        assertTrue(host.isContentAttached, "asking again while it's up changes nothing")

        window.orderOut(nil)
        host.detachIfHidden()
        assertFalse(host.isContentAttached, "a later try (full screen exit, occlusion) takes it out once hidden")

        // Reopen, close again, and reopen before the queued try runs.
        host.attachContent()
        window.orderFrontRegardless()
        await pumpContentHost(window)
        host.windowWillClose()
        host.attachContent()
        window.orderOut(nil)
        host.detachIfHidden()
        assertTrue(host.isContentAttached, "a reopen cancels the close's pending detach")

        window.orderFrontRegardless()
        host.windowWillClose()
        window.orderOut(nil)
        host.detachIfHidden()
        host.detachIfHidden()
        assertFalse(host.isContentAttached, "repeat tries after the detach are harmless")
        window.close()
    }

    runSuite("Reopening the main window on another page reports the page it closed on, once") {
        let model = TranscriptedSettingsNavigationModel(
            selectedPage: .home,
            pageViewSink: { _, _ in },
            navigationSink: { _, _, _ in }
        )
        model.isWindowOpen = true
        model.present(page: .today, source: "test")
        assertEqual(model.takePagesLeftWhileClosed(), [], "a presentation while open leaves nothing to finish")

        model.windowDidClose()
        assertFalse(model.isWindowOpen, "closing marks the window closed")
        model.isWindowOpen = true
        model.present(page: .home, source: "menu_bar")
        assertEqual(model.takePagesLeftWhileClosed(), [.today], "Stats closed, Meetings reopened: Stats still owes its leaving work")
        assertEqual(model.takePagesLeftWhileClosed(), [], "each left page is reported once")

        model.windowDidClose()
        model.isWindowOpen = true
        model.present(page: .home, source: "dock_icon")
        assertEqual(model.takePagesLeftWhileClosed(), [], "reopening on the same page keeps its state: nothing to finish")

        // Two closes before the shell reads it: both pages still owe it,
        // unless the window came back to one of them.
        model.windowDidClose()
        model.isWindowOpen = true
        model.present(page: .dictations, source: "test")
        model.windowDidClose()
        model.isWindowOpen = true
        model.present(page: .people, source: "test")
        assertEqual(model.takePagesLeftWhileClosed(), [.home, .dictations], "every page left while closed is reported")

        model.windowDidClose()
        model.isWindowOpen = true
        model.present(page: .home, source: "test")
        model.windowDidClose()
        model.isWindowOpen = true
        model.present(page: .people, source: "test")
        assertEqual(model.takePagesLeftWhileClosed(), [.home], "the page the window came back to is dropped, a later one left is kept")

        // The retired file page lands on Meetings, so reopening there from
        // Meetings is the same page.
        model.present(page: .home, source: "test")
        model.windowDidClose()
        model.isWindowOpen = true
        model.present(page: .files, source: "test")
        assertEqual(model.takePagesLeftWhileClosed(), [], "a redirected page compares as the page it lands on")
    }

    runSuite("A ⌘F focus request focuses the search field once, not on every reopen") {
        var latch = SettingsFocusRequestLatch()
        assertFalse(latch.take(0), "no request yet: showing the page doesn't focus Search")
        assertTrue(latch.take(1), "a new ⌘F focuses the field")
        assertFalse(latch.take(1), "the same request again (page shown again, window reopened) doesn't")
        assertFalse(latch.take(1), "still not on a later reopen")
        assertTrue(latch.take(3), "the next ⌘F focuses again")
        assertFalse(latch.take(2), "an older token never refocuses")
    }
}
