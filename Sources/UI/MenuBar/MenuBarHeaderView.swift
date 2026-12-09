// MenuBarHeaderView.swift
// Top status zone for the menubar popover.

import AppKit
import QuartzCore

struct MenuBarHeaderSmokeSnapshot: Codable, Equatable {
    let statusText: String
    let detailText: String
    let warningText: String
    let isReady: Bool
}

@MainActor
final class MenuBarHeaderView: NSView {
    private let statusDot = NSView()
    private let statusLabel = NSTextField(labelWithString: "Ready")
    private let progressBar = NSProgressIndicator()
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let warningIconView = NSImageView()
    private let warningLabel = NSTextField(wrappingLabelWithString: "")
    // Clear button over the warning row, so the warning is clickable (and
    // one VoiceOver element) when it has a fix to open.
    private let warningButton = MenuBarWarningButton(frame: .zero)
    // The warning's hover and press fill, behind its icon and text. A plain
    // view the header owns, so the fill never depends on how AppKit draws
    // a borderless button.
    private let warningFillView = NSView()
    /// How far the fill reaches past the warning text, so the text doesn't
    /// touch its edge. The popover's inner padding has room for it.
    private static let warningFillOutset = NSSize(width: 6, height: 2)

    /// Runs the warning's fix (open Accessibility settings).
    var onWarningAction: ((MenuBarShortcutWarningPresentation.Action) -> Void)?
    private var currentWarningAction: MenuBarShortcutWarningPresentation.Action?

    private var currentWarmupStatus: MeetingSessionController.ModelWarmupStatus = .ready
    private var currentHotkeyError: String?
    private var currentStatusTone: MenuBarHeaderStatusPresentation.Tone = .ready
    private var currentCapturePhase: MenuBarMeetingCapturePhase?

    override init(frame: NSRect) {
        super.init(frame: frame)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private func setupViews() {
        // The warning fill reaches a few points past the header's edges.
        clipsToBounds = false

        warningFillView.wantsLayer = true
        warningFillView.layer?.cornerRadius = MenuTokens.cardCornerRadius
        warningFillView.layer?.cornerCurve = .continuous
        warningFillView.isHidden = true
        addSubview(warningFillView)

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = MenuTokens.statusDotSize / 2
        addSubview(statusDot)

        statusLabel.font = MenuTokens.Font.headerStatus
        statusLabel.textColor = MenuTokens.textSecondaryNS
        statusLabel.lineBreakMode = .byTruncatingTail
        addSubview(statusLabel)

        progressBar.style = .bar
        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 1
        addSubview(progressBar)

        detailLabel.font = MenuTokens.Font.headerDetail
        detailLabel.textColor = MenuTokens.textSecondaryNS
        detailLabel.maximumNumberOfLines = 2
        // End a cut-off detail with an ellipsis; the tooltip has it all.
        detailLabel.cell?.truncatesLastVisibleLine = true
        addSubview(detailLabel)

        if let image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Warning") {
            warningIconView.image = image
            warningIconView.contentTintColor = MenuTokens.statusOrangeNS
        }
        warningIconView.setAccessibilityElement(false)
        addSubview(warningIconView)

        warningLabel.font = MenuTokens.Font.headerDetail
        warningLabel.textColor = MenuTokens.textSecondaryNS
        warningLabel.maximumNumberOfLines = 4
        addSubview(warningLabel)

        warningButton.isBordered = false
        warningButton.title = ""
        warningButton.target = self
        warningButton.action = #selector(handleWarningClicked)
        warningButton.isHidden = true
        warningButton.onInteractionChange = { [weak self] animated in
            self?.applyWarningFill(animated: animated)
        }
        addSubview(warningButton)
    }

    /// Same hover and press fill as the popover's flat rows.
    private func applyWarningFill(animated: Bool) {
        guard let layer = warningFillView.layer else { return }
        let color: NSColor
        if warningButton.isPressing {
            color = MenuTokens.flatRowPressedNS
        } else if warningButton.isHovering {
            color = MenuTokens.flatRowHoverNS
        } else {
            color = .clear
        }
        let resolved = menuResolvedCGColor(color)
        let duration = AccessibilityDisplayPolicy.motionDuration(0.12)
        if animated, duration > 0 {
            let fade = CABasicAnimation(keyPath: "backgroundColor")
            fade.fromValue = layer.presentation()?.backgroundColor ?? layer.backgroundColor
            fade.toValue = resolved
            fade.duration = duration
            layer.add(fade, forKey: "backgroundFade")
        } else {
            layer.removeAnimation(forKey: "backgroundFade")
        }
        layer.backgroundColor = resolved
    }

    @objc private func handleWarningClicked() {
        guard let currentWarningAction else { return }
        onWarningAction?(currentWarningAction)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if !warningButton.isHidden {
            addCursorRect(warningButton.frame, cursor: .pointingHand)
        }
    }

    override func layout() {
        super.layout()

        let isReady = currentWarmupStatus.isReadyForMenuHeader
        let hasWarning = currentHotkeyError?.isEmpty == false
        // No title: a ready, idle header shows only a warning (if any). The
        // status line appears while starting or saving a meeting, making a
        // transcript, or warming up.
        let showsStatus = showsStatusRow

        statusDot.isHidden = !showsStatus
        statusLabel.isHidden = !showsStatus
        if showsStatus {
            let dotSize = MenuTokens.statusDotSize
            let labelHeight = MenuBarHeaderLayoutPolicy.statusLabelHeight
            let labelY: CGFloat = 2
            statusDot.frame = NSRect(x: 0, y: labelY + floor((labelHeight - dotSize) / 2), width: dotSize, height: dotSize)
            statusLabel.frame = NSRect(x: dotSize + 8, y: labelY, width: bounds.width - dotSize - 8, height: labelHeight)
        }

        progressBar.isHidden = !showsWarmupProgress
        detailLabel.isHidden = isReady
        if !isReady {
            if showsWarmupProgress {
                progressBar.frame = NSRect(
                    x: 0,
                    y: MenuBarHeaderLayoutPolicy.warmupProgressTop(showsWarmupStatus: showsStatus),
                    width: bounds.width,
                    height: 8
                )
            }
            detailLabel.frame = NSRect(
                x: 0,
                y: MenuBarHeaderLayoutPolicy.warmupDetailTop(
                    showsProgress: showsWarmupProgress,
                    showsWarmupStatus: showsStatus
                ),
                width: bounds.width,
                height: MenuBarHeaderLayoutPolicy.detailHeight
            )
        }

        warningIconView.isHidden = !hasWarning
        warningLabel.isHidden = !hasWarning
        if hasWarning {
            let warningY = MenuBarHeaderLayoutPolicy.warningTop(
                isReady: isReady,
                showsStatus: showsStatus,
                showsProgress: showsWarmupProgress,
                showsWarmupStatus: showsStatus
            )
            let warningHeight = warningTextHeight(forWidth: bounds.width)
            warningIconView.frame = NSRect(x: 0, y: warningY + 1, width: 12, height: 12)
            // The label's first line is ~13.5 pt tall at the small role; the
            // icon sits centred on it.
            warningLabel.frame = NSRect(
                x: 18,
                y: warningY - 1,
                width: bounds.width - 18,
                height: warningHeight
            )
            warningButton.frame = NSRect(
                x: 0,
                y: warningY - 1,
                width: bounds.width,
                height: warningHeight
            )
            warningFillView.frame = warningButton.frame.insetBy(
                dx: -Self.warningFillOutset.width,
                dy: -Self.warningFillOutset.height
            )
        }
        warningFillView.isHidden = warningButton.isHidden
        window?.invalidateCursorRects(for: self)
    }

    func update(
        warmupStatus: MeetingSessionController.ModelWarmupStatus,
        shortcutWarning: MenuBarShortcutWarningPresentation?,
        isMeetingRecording: Bool = false,
        transcribingStatus: String? = nil,
        capturePhase: MenuBarMeetingCapturePhase? = nil
    ) {
        currentWarmupStatus = warmupStatus
        currentHotkeyError = shortcutWarning?.text
        currentWarningAction = shortcutWarning?.action
        currentCapturePhase = capturePhase

        let isReady = warmupStatus.isReadyForMenuHeader
        let status = MenuBarHeaderStatusPresentation.resolve(
            isReady: isReady,
            isMeetingRecording: isMeetingRecording,
            warmupSubtitle: warmupStatus.subtitle,
            transcribingStatus: transcribingStatus,
            capturePhase: capturePhase,
            dictationStatus: warmupStatus.dictationStatus,
            meetingsStatus: warmupStatus.meetingsStatus
        )
        currentStatusTone = status.tone
        statusLabel.stringValue = status.text
        applyStatusDotColor()
        progressBar.doubleValue = warmupStatus.progress
        detailLabel.stringValue = isReady ? "" : warmupStatus.detail
        detailLabel.toolTip = detailLabel.stringValue.isEmpty ? nil : detailLabel.stringValue
        warningLabel.stringValue = shortcutWarning?.text ?? ""
        warningButton.isHidden = warningLabel.stringValue.isEmpty || currentWarningAction == nil
        // The button carries the same text, so VoiceOver reads it once.
        warningLabel.setAccessibilityElement(warningButton.isHidden)
        warningButton.setAccessibilityLabel(shortcutWarning?.text)
        warningButton.toolTip = shortcutWarning?.action == nil ? nil : shortcutWarning?.text

        needsLayout = true
        invalidateIntrinsicContentSize()
    }

    private func applyStatusDotColor() {
        let color: NSColor
        switch currentStatusTone {
        case .recording:
            color = MenuTokens.statusRecordingNS
        case .ready:
            // Ready is neutral; green is only for something happening now.
            color = MenuTokens.statusReadyNS
        case .working:
            color = MenuTokens.statusLiveNS
        case .caution:
            color = MenuTokens.statusOrangeNS
        }
        statusDot.layer?.backgroundColor = menuResolvedCGColor(color)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStatusDotColor()
        applyWarningFill(animated: false)
    }

    /// The header's height when laid out `width` points wide. The warning row
    /// grows with its text, so the height depends on the width.
    func intrinsicHeight(forWidth width: CGFloat) -> CGFloat {
        let isReady = currentWarmupStatus.isReadyForMenuHeader
        let hasWarning = currentHotkeyError?.isEmpty == false
        // When models are ready, the status line only takes space for work
        // with no status already shown by the primary buttons.
        return MenuBarHeaderLayoutPolicy.intrinsicHeight(
            isReady: isReady,
            hasWarning: hasWarning,
            isRecording: isReady && showsStatusRow,
            warningTextHeight: warningTextHeight(forWidth: width),
            showsProgress: showsWarmupProgress,
            showsWarmupStatus: showsStatusRow
        )
    }

    /// How tall the warning text wraps to beside its icon. Before the first
    /// layout (no width yet) it reserves the most it can need.
    private func warningTextHeight(forWidth width: CGFloat) -> CGFloat {
        let textWidth = width - 18
        guard textWidth > 0, let cell = warningLabel.cell else {
            return MenuBarHeaderLayoutPolicy.maxWarningTextHeight
        }
        let measured = cell.cellSize(
            forBounds: NSRect(x: 0, y: 0, width: textWidth, height: .greatestFiniteMagnitude)
        ).height
        return MenuBarHeaderLayoutPolicy.warningTextHeight(measured: measured)
    }

    var keyboardFocusableWarning: NSView? {
        warningButton.isHidden ? nil : warningButton
    }

    private var showsWarmupProgress: Bool {
        !currentWarmupStatus.isReadyForMenuHeader && currentStatusTone != .caution
    }

    /// A ready header lets the meeting button carry the capture state.
    private var showsStatusRow: Bool {
        if currentStatusTone == .caution { return true }
        guard currentStatusTone != .recording, currentCapturePhase != .saving else { return false }
        if currentCapturePhase == .starting, currentWarmupStatus.isReadyForMenuHeader { return false }
        return !currentWarmupStatus.isReadyForMenuHeader || currentStatusTone != .ready
    }

    var smokeSnapshot: MenuBarHeaderSmokeSnapshot {
        MenuBarHeaderSmokeSnapshot(
            statusText: statusLabel.stringValue,
            detailText: detailLabel.stringValue,
            warningText: warningLabel.stringValue,
            isReady: currentWarmupStatus.isReadyForMenuHeader
        )
    }
}

/// The clear button over a fixable header warning. It reports hover and
/// press so the header can draw the flat rows' fill behind the warning.
@MainActor
private final class MenuBarWarningButton: NSButton {
    /// Called when hover or press changes; `true` means ease the change.
    var onInteractionChange: ((Bool) -> Void)?
    private(set) var isHovering = false
    /// Follows NSButton's own highlight, which turns off while the pointer
    /// is dragged off mid-press and back on when it returns.
    var isPressing: Bool { isHighlighted && !isHidden }
    private var trackingAreaRef: NSTrackingArea?

    override var isHidden: Bool {
        didSet {
            // A hidden button gets no mouse-exited, so don't keep a stale hover.
            guard isHidden, isHovering else { return }
            isHovering = false
            onInteractionChange?(false)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard isEnabled, !isHovering else { return }
        isHovering = true
        onInteractionChange?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        guard isHovering else { return }
        isHovering = false
        onInteractionChange?(true)
    }

    override var isHighlighted: Bool {
        didSet {
            // Presses snap so activation feels immediate.
            guard isHighlighted != oldValue else { return }
            onInteractionChange?(false)
        }
    }
}
