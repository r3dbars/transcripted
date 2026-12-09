import SwiftUI
import AppKit

@MainActor
final class TranscriptedOnboardingWindowController: NSWindowController, NSWindowDelegate {
    private let makeView: () -> PermissionsOnboardingView
    private let onPresent: (String) -> Void
    private let onDidClose: () -> Void
    private let isOnboardingCompleted: () -> Bool
    private var hostingController: NSHostingController<PermissionsOnboardingView>?
    private var presentationGeneration: UInt64 = 0

    init(
        makeView: @escaping () -> PermissionsOnboardingView,
        onPresent: @escaping (String) -> Void = { _ in },
        onDidClose: @escaping () -> Void = {},
        isOnboardingCompleted: @escaping () -> Bool = { PermissionsOnboardingPreferences.hasCompleted() }
    ) {
        self.makeView = makeView
        self.onPresent = onPresent
        self.onDidClose = onDidClose
        self.isOnboardingCompleted = isOnboardingCompleted
        // Defer NSWindow + NSHostingController creation until `present`:
        // avoids creating an NSWindow on unused reads or during quit
        // (Sidecar XPC hang APPLE-MACOS-3K) and allows full teardown on close.
        super.init(window: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var isVisible: Bool {
        window?.isVisible == true
    }

    func present(entrypoint: String = "unknown") {
        presentationGeneration &+= 1
        let window = ensureWindow()
        let wasVisible = window.isVisible
        if let hostingController {
            hostingController.rootView = makeView()
            if window.contentViewController !== hostingController {
                window.contentViewController = hostingController
            }
        } else {
            let hosting = NSHostingController(rootView: makeView())
            hostingController = hosting
            window.contentViewController = hosting
        }
        // Reopening setup from the menu bar or Dock while it's already up
        // brings it forward where the person left it (say, next to System
        // Settings); only a fresh showing is centered.
        if !wasVisible {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if !wasVisible {
            onPresent(entrypoint)
        }
    }

    func dismiss() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        let expectedGeneration = presentationGeneration
        // Once setup is finished, tear down on the next main-queue turn after
        // AppKit finishes closing the window so SwiftUI's `onDisappear` runs
        // cleanly first. Leaving the hosting view attached to an ordered-out
        // window keeps its backing store alive, re-renders on every STTRouter
        // change, and runs TCC `checkAllPermissions()` on every app
        // activation. Mid-setup the hosting view is kept so a reopen resumes
        // the same step and session state.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.teardownIfHidden(expectedGeneration: expectedGeneration)
            }
        }
    }

    private func ensureWindow() -> NSWindow {
        if let window {
            window.delegate = self
            return window
        }
        let window = TranscriptedOnboardingWindow.make(preferredSize: PermissionsOnboardingView.preferredSize)
        window.delegate = self
        self.window = window
        return window
    }

    private func teardownIfHidden(expectedGeneration: UInt64) {
        guard presentationGeneration == expectedGeneration else { return }
        guard let window = self.window, !window.isVisible else { return }
        guard OnboardingPermissionLifecyclePolicy.shouldTearDownWindowOnClose(
            onboardingCompleted: isOnboardingCompleted()
        ) else { return }
        window.delegate = nil
        window.contentViewController = nil
        hostingController = nil
        self.window = nil
        onDidClose()
    }
}
