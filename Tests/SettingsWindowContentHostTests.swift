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
    }
}

@MainActor
private func pumpContentHost(_ window: NSWindow) async {
    for _ in 0..<6 {
        window.layoutIfNeeded()
        window.displayIfNeeded()
        RunLoop.main.run(mode: .default, before: Date())
        await Task.yield()
    }
}

@MainActor
func testSettingsWindowContentHost() async {
    await runSuite("A closed main window does no SwiftUI work and reopens with its state") {
        _ = NSApplication.shared
        let ticker = ContentHostTicker()
        let probe = ContentHostProbe()
        let hosting = NSHostingController(rootView: ContentHostProbeView(ticker: ticker, probe: probe))
        let host = SettingsWindowContentHost(content: hosting)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        window.orderFrontRegardless()
        await pumpContentHost(window)

        assertTrue(host.isContentAttached, "the root starts in the window")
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
        assertEqual(window.frame, frameWhileClosed, "taking the root out and back leaves the window frame alone")
        assertEqual(hosting.view.frame.size, host.view.bounds.size, "the root fills the window again")

        window.close()
    }
}
