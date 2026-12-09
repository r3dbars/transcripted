// PasteLastDictationFeedback.swift
// The small card by the pointer after the island's Paste again, used only
// when a new take already holds the island by the time the paste finishes
// (`DictationSessionController.showPasteAgainOutcome` returns false).
// Otherwise the island shows the result itself.

import AppKit

enum PasteLastDictationFeedbackTone: Equatable {
    case success
    case caution
}

struct PasteLastDictationFeedback: Equatable {
    let title: String
    let detail: String
    let tone: PasteLastDictationFeedbackTone
    let dismissDelayNanoseconds: UInt64

    var accessibilityValue: String {
        detail.isEmpty ? title : "\(title). \(detail)"
    }

    static func presentation(for outcome: TextPasteOutcome) -> PasteLastDictationFeedback {
        switch outcome {
        case .pasted, .likelyPasted:
            return PasteLastDictationFeedback(
                title: "Pasted",
                detail: "Text went to the focused app.",
                tone: .success,
                dismissDelayNanoseconds: 1_500_000_000
            )
        case .copied(let message, reason: .pasteNotConfirmed):
            // The paste may well have landed, so don't title it a failure.
            return PasteLastDictationFeedback(
                title: "Paste not confirmed",
                detail: message,
                tone: .caution,
                dismissDelayNanoseconds: 4_000_000_000
            )
        case .copied(let message, reason: _):
            return PasteLastDictationFeedback(
                title: "Copied instead",
                detail: message,
                tone: .caution,
                dismissDelayNanoseconds: 4_000_000_000
            )
        case .failed(let message, reason: _):
            return PasteLastDictationFeedback(
                title: "Couldn't paste again",
                detail: message,
                tone: .caution,
                dismissDelayNanoseconds: 4_500_000_000
            )
        }
    }
}

@MainActor
final class PasteLastDictationFeedbackPresenter {
    static let shared = PasteLastDictationFeedbackPresenter()

    private var panel: PasteLastDictationFeedbackPanel?
    private var dismissTask: Task<Void, Never>?
    /// Bumped on every `present`, so a fade-out that finishes after a newer
    /// notice arrived never tears that notice down.
    private var presentationGeneration = 0

    /// The exit is quicker than the entrance, so a notice leaves without
    /// lingering but still arrives softly.
    private static let enterDuration: TimeInterval = 0.18
    private static let exitDuration: TimeInterval = 0.15

    /// Internal (not private) so the fast tests can build one without the singleton.
    init() {}

    func present(_ feedback: PasteLastDictationFeedback) {
        dismissTask?.cancel()
        dismissTask = nil
        presentationGeneration &+= 1
        let generation = presentationGeneration

        let panel = panel ?? makePanel()
        self.panel = panel
        let view = PasteLastDictationFeedbackView(feedback: feedback)
        panel.contentView = view
        panel.setContentSize(view.preferredSize)
        panel.setFrameOrigin(origin(for: view.preferredSize))
        // Ease the notice in instead of snapping to full opacity. If it is already
        // on screen (a back-to-back notice, maybe mid fade-out), retarget the
        // fade from wherever it is instead of jumping to full opacity.
        if !panel.isVisible {
            panel.alphaValue = 0
        }
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = AccessibilityDisplayPolicy.motionDuration(Self.enterDuration)
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
        NSAccessibility.post(
            element: panel,
            notification: .announcementRequested,
            userInfo: [.announcement: feedback.accessibilityValue]
        )

        dismissTask = Task { @MainActor [weak self, weak panel] in
            do {
                try await Task.sleep(nanoseconds: feedback.dismissDelayNanoseconds)
            } catch {
                return
            }
            guard let self, let panel, self.panel === panel,
                  self.presentationGeneration == generation else { return }
            self.dismissTask = nil
            // Ease the notice out so it does not vanish mid-read.
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = AccessibilityDisplayPolicy.motionDuration(Self.exitDuration)
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 0
            }, completionHandler: { [weak self, weak panel] in
                Task { @MainActor [weak self, weak panel] in
                    guard let self, let panel, self.panel === panel else { return }
                    // A newer notice presented during the fade retargets it back
                    // to full opacity; only the latest notice's own fade tears down.
                    guard self.presentationGeneration == generation else { return }
                    panel.orderOut(nil)
                    panel.alphaValue = 1
                }
            })
        }
    }

    func makePanel() -> PasteLastDictationFeedbackPanel {
        PasteLastDictationFeedbackPanel(
            contentRect: NSRect(origin: .zero, size: PasteLastDictationFeedbackView.size),
            styleMask: [],
            backing: .buffered,
            defer: true
        )
    }

    private func origin(for size: NSSize) -> NSPoint {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let inset: CGFloat = 12
        let preferred = NSPoint(x: mouse.x - size.width / 2, y: mouse.y + 18)
        let x = min(max(preferred.x, visible.minX + inset), visible.maxX - size.width - inset)
        let y = min(max(preferred.y, visible.minY + inset), visible.maxY - size.height - inset)
        return NSPoint(x: x, y: y)
    }
}

/// Internal (not private) so the fast tests can build one and check it stays
/// out of screen capture.
final class PasteLastDictationFeedbackPanel: NSPanel {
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
        level = .popUpMenu
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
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

final class PasteLastDictationFeedbackView: NSView {
    private static let padding: CGFloat = 14
    private static let titleHeight: CGFloat = 18
    /// Two lines of detail: the card's height for a short message.
    private static let minDetailHeight: CGFloat = 34
    /// Four lines of detail at the small role (about 13.5 pt a line), so a
    /// long fallback message still ends with what to do ("press ⌘V").
    private static let maxDetailHeight: CGFloat = 58
    static let maxDetailLines = 4
    private static let textSpacing: CGFloat = 4
    private static let indicatorWidth: CGFloat = 8
    private static let indicatorGap: CGFloat = 10
    /// The card's size with a two-line detail; longer details make it taller.
    static let size = NSSize(width: 292, height: padding * 2 + titleHeight + textSpacing + minDetailHeight)
    private static let textWidth: CGFloat = size.width - padding - indicatorWidth - indicatorGap - padding

    /// How tall the detail row is for this card's text, measured in `init`.
    private var detailHeight: CGFloat = PasteLastDictationFeedbackView.minDetailHeight
    /// The card's size for its text: the fixed width, tall enough for the detail.
    var preferredSize: NSSize {
        NSSize(
            width: Self.size.width,
            height: Self.padding * 2 + Self.titleHeight + Self.textSpacing + detailHeight
        )
    }

    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let indicator = NSView(frame: .zero)
    private let tone: PasteLastDictationFeedbackTone

    init(feedback: PasteLastDictationFeedback) {
        tone = feedback.tone
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        wantsLayer = true
        layer?.cornerRadius = DesignTokens.Radius.surface
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1

        indicator.wantsLayer = true
        indicator.layer?.cornerRadius = 4
        indicator.layer?.cornerCurve = .continuous
        addSubview(indicator)
        applyLayerColors()

        titleLabel.stringValue = feedback.title
        titleLabel.font = TextRole.body.nsFont(weight: .semibold)
        titleLabel.textColor = DesignTokens.NS.ink
        titleLabel.lineBreakMode = .byTruncatingTail
        addSubview(titleLabel)

        detailLabel.stringValue = feedback.detail
        detailLabel.font = TextRole.small.nsFont()
        detailLabel.textColor = DesignTokens.NS.ink2
        detailLabel.cell?.usesSingleLineMode = false
        detailLabel.lineBreakMode = .byWordWrapping
        detailLabel.maximumNumberOfLines = Self.maxDetailLines
        detailLabel.cell?.truncatesLastVisibleLine = true
        addSubview(detailLabel)
        let measured = detailLabel.cell?.cellSize(
            forBounds: NSRect(x: 0, y: 0, width: Self.textWidth, height: .greatestFiniteMagnitude)
        ).height ?? Self.minDetailHeight
        detailHeight = min(max(measured.rounded(.up), Self.minDetailHeight), Self.maxDetailHeight)
        setFrameSize(preferredSize)

        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Paste again")
        setAccessibilityValue(feedback.accessibilityValue)
        needsLayout = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Layer colors don't follow light and dark on their own; resolve them
    /// against this view's appearance, now and whenever it changes.
    private func applyLayerColors() {
        let opacity: CGFloat = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ? 1 : 0.96
        layer?.backgroundColor = menuResolvedCGColor(DesignTokens.NS.paper).copy(alpha: opacity)
        layer?.borderColor = menuResolvedCGColor(DesignTokens.NS.hairline)
        indicator.layer?.backgroundColor = indicator.menuResolvedCGColor(indicatorColor(for: tone))
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayerColors()
    }

    override func layout() {
        super.layout()
        let pad = Self.padding
        let indicatorSize = NSSize(width: Self.indicatorWidth, height: 32)
        indicator.frame = NSRect(
            x: pad,
            y: (bounds.height - indicatorSize.height) / 2,
            width: indicatorSize.width,
            height: indicatorSize.height
        )

        let textX = indicator.frame.maxX + Self.indicatorGap
        let textWidth = bounds.width - textX - pad
        titleLabel.frame = NSRect(
            x: textX, y: pad + detailHeight + Self.textSpacing, width: textWidth, height: Self.titleHeight
        )
        detailLabel.frame = NSRect(x: textX, y: pad, width: textWidth, height: detailHeight)
    }

    private func indicatorColor(for tone: PasteLastDictationFeedbackTone) -> NSColor {
        switch tone {
        case .success:
            // Pasted is "just worked": the one other place green belongs.
            return DesignTokens.NS.live
        case .caution:
            return DesignTokens.NS.attention
        }
    }
}
