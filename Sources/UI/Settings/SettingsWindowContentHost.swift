import AppKit

/// The main window's content view controller. It holds the SwiftUI root as a
/// child so the window controller can take it out of the window while the
/// window is closed and put it back before the window shows again.
///
/// Why: the window is kept after close (`isReleasedWhenClosed = false`), and a
/// SwiftUI hosting view that is still in an ordered-out window keeps updating,
/// laying out and rendering, including SwiftUI's accessibility pass, on
/// every published change, app activation, wake or appearance change. Idle
/// 8h+ sessions hung the main thread there (Sentry APPLE-MACOS-3K). Out of the
/// window, the graph does no work at all; its `@State` lives on in the child
/// controller, so reopening shows the same window.
@MainActor
final class SettingsWindowContentHost: NSViewController {
    let content: NSViewController

    init(content: NSViewController) {
        self.content = content
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// True while the SwiftUI root is in the window.
    var isContentAttached: Bool {
        isViewLoaded && content.view.superview === view
    }

    override func loadView() {
        // Same starting size the hosting view would have given the window.
        view = NSView(frame: NSRect(origin: .zero, size: content.view.frame.size))
        attachContent()
    }

    /// Puts the SwiftUI root back. Call before the window orders front.
    func attachContent() {
        guard !isContentAttached else { return }
        if content.parent !== self {
            addChild(content)
        }
        let child = content.view
        child.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(child)
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            child.topAnchor.constraint(equalTo: view.topAnchor),
            child.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    /// Takes the SwiftUI root out of the window so a closed window does no
    /// SwiftUI work. The child controller, and so the view's state, stays.
    func detachContent() {
        guard isContentAttached else { return }
        content.view.removeFromSuperview()
    }
}
