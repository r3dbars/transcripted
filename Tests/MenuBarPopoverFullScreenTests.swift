// MenuBarPopoverFullScreenTests.swift
// Guards that the menu bar popover can open over another app's full-screen
// Space, with Show in Dock off (.accessory) and on or during capture
// (.regular). Builds real windows; every one sits far off any display, so
// nothing appears on screen while the suite runs.

import AppKit
import Foundation

@MainActor
func testMenuBarPopoverFullScreen() async {
    _ = NSApplication.shared
    let originalPolicy = NSApp.activationPolicy()
    defer { NSApp.setActivationPolicy(originalPolicy) }

    // Well outside every display's frame, so a shown popover never draws on screen.
    let offscreen = NSRect(x: -40_000, y: -40_000, width: 24, height: 22)

    for (label, policy) in [("Show in Dock off", NSApplication.ActivationPolicy.accessory), ("Show in Dock on or capturing", .regular)] {
        NSApp.setActivationPolicy(policy)

        runSuite("menu popover window joins a full-screen Space (\(label))") {
            let host = NSWindow(contentRect: offscreen, styleMask: [.borderless], backing: .buffered, defer: false)
            host.isReleasedWhenClosed = false
            let button = NSButton(frame: NSRect(origin: .zero, size: offscreen.size))
            host.contentView?.addSubview(button)
            host.orderFrontRegardless()
            defer { host.orderOut(nil) }

            let (popover, content) = makeMenuTestPopover()
            let presentation = MenuBarPopoverPresentation()
            let presented = presentation.show(popover, relativeTo: button)
            assertTrue(presented, "show reports a popover it left open")
            assertTrue(popover.isShown, "the popover is open after show")
            let behavior = content.view.window?.collectionBehavior ?? []
            assertTrue(
                behavior.contains(.fullScreenAuxiliary),
                "without .fullScreenAuxiliary a .regular app's popover lands on its own Space and never shows over a full-screen app"
            )
            assertFalse(
                behavior.contains(.canJoinAllSpaces),
                "the menu itself must not follow the person to every Space"
            )
            presentation.close(popover)
            assertFalse(popover.isShown, "close dismisses the popover")
        }

        runSuite("fallback anchor opens the popover above full-screen apps (\(label))") {
            let panel = MenuBarPopoverAnchorPanel(screenRect: offscreen)
            assertTrue(
                panel.level.rawValue >= NSWindow.Level.screenSaver.rawValue,
                "full-screen apps cover .statusBar; the anchor sits at .screenSaver"
            )
            assertTrue(
                panel.collectionBehavior.contains([.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]),
                "the anchor must exist on the full-screen Space the person clicked from"
            )
            assertTrue(panel.collectionBehavior.contains(.ignoresCycle), "the anchor is never in the window cycle")
            assertFalse(panel.canBecomeKey, "the anchor never takes focus")
            assertFalse(panel.canBecomeMain, "the anchor is never a main window")
            assertTrue(panel.ignoresMouseEvents, "the anchor never eats clicks")
            assertFalse(panel.hidesOnDeactivate, "the anchor stays while another app is active")
            assertEqual(panel.frame, offscreen, "the anchor keeps the status item's frame, outside visibleFrame")

            panel.orderFrontRegardless()
            defer { panel.orderOut(nil) }
            let (popover, content) = makeMenuTestPopover()
            popover.show(relativeTo: panel.anchorView.bounds, of: panel.anchorView, preferredEdge: .minY)
            defer { popover.close() }
            assertTrue(popover.isShown, "a popover opens from the anchor")
            let level = content.view.window?.level.rawValue ?? Int.min
            assertTrue(
                level >= NSWindow.Level.screenSaver.rawValue,
                "the popover takes the anchor's level, so it draws above a full-screen app"
            )
        }
    }
}

@MainActor
private func makeMenuTestPopover() -> (NSPopover, NSViewController) {
    let popover = NSPopover()
    popover.animates = false
    popover.behavior = .transient
    let content = NSViewController()
    content.view = NSView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
    popover.contentViewController = content
    return (popover, content)
}
