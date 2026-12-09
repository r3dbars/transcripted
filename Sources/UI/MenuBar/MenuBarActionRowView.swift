import AppKit
import QuartzCore

struct MenuBarActionRowSmokeSnapshot: Codable, Equatable {
    let title: String
    /// What the row shows on screen; a `.button` shows a shorter title.
    let displayTitle: String
    let detail: String
    /// A button's setup or failure detail, shown on hover.
    let toolTip: String
    let trailingText: String
    let automationIdentifier: String
    let isVisible: Bool
    let isEnabled: Bool
}

@MainActor
final class MenuBarActionRowView: NSControl {
    enum Tone {
        case standard
        case warning
        case recording
    }

    enum Size {
        case primary
        case utility
        /// A small filled button, laid out two to a row. Shows a short title
        /// and, when it fits, the shortcut; the full title stays the
        /// accessibility label and the detail moves to the tooltip.
        case button
    }

    var onPress: (() -> Void)?
    /// Fires when the pointer lands on an enabled row (the hover tick).
    var onHoverStart: (() -> Void)?
    /// Fires on mouse-down of an enabled row (the press click).
    var onPressStart: (() -> Void)?
    /// Keeps a button's quiet fill at rest on a full-width row, so the
    /// "Restart to Update" callout reads as a button like Record and Dictate.
    var restsFilled = false { didSet { updateAppearance() } }

    private let symbolWellView = NSView()
    private let symbolView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let trailingLabel = NSTextField(labelWithString: "")

    // Hover eases in and out; presses snap so activation feels immediate.
    private var isHovering = false { didSet { updateAppearance(animated: true) } }
    private var isPressing = false { didSet { updateAppearance() } }
    private var trackingAreaRef: NSTrackingArea?
    private var rowTone: Tone = .standard
    private var rowSize: Size = .utility
    /// What the current glyph was built from. Refreshes repeat the same row
    /// often, so an unchanged symbol, title and size keeps its image.
    private var symbolImageKey: (symbolName: String, title: String, size: Size)?
    private var currentHeight: CGFloat = 26
    private var rowTitle = ""
    private var fullTrailingText = ""

    override var isHidden: Bool {
        didSet {
            if isHidden != oldValue {
                resetInteraction()
            }
        }
    }

    override var isEnabled: Bool {
        didSet {
            if isEnabled != oldValue {
                resetInteraction()
            }
            setAccessibilityEnabled(isEnabled)
            updateAppearance()
            window?.invalidateCursorRects(for: self)
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: currentHeight)
    }

    /// `displayTitle` is the shorter text a `.button` shows; `title` stays
    /// the smoke snapshot title. Pass an explicit accessibility label when
    /// a short title omits context that VoiceOver should announce.
    func update(
        symbolName: String,
        title: String,
        displayTitle: String? = nil,
        accessibilityLabel: String? = nil,
        detail: String,
        trailingText: String? = nil,
        tone: Tone = .standard,
        size: Size = .utility,
        isEnabled: Bool = true
    ) {
        rowTone = tone
        rowSize = size
        rowTitle = title
        self.isEnabled = isEnabled
        let visibleTitle = displayTitle ?? title
        setAccessibilityLabel(accessibilityLabel ?? visibleTitle)
        setAccessibilityHelp(detail.isEmpty ? nil : detail)
        toolTip = size == .button && !detail.isEmpty ? detail : nil

        titleLabel.stringValue = visibleTitle
        // A button has no room for a second line; its detail is the tooltip.
        detailLabel.stringValue = size == .button ? "" : detail
        detailLabel.isHidden = detailLabel.stringValue.isEmpty
        updateTrailingText(trailingText ?? "")
        currentHeight = resolvedHeight()

        let alreadyShowsSymbol = symbolImageKey.map {
            $0.symbolName == symbolName && $0.title == title && $0.size == size
        } ?? false
        if !alreadyShowsSymbol,
           let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: title) {
            // The glyph's weight matches its title: regular beside a utility
            // row's regular title, medium beside a button's medium one.
            symbolView.image = image.withSymbolConfiguration(
                NSImage.SymbolConfiguration(
                    pointSize: size == .utility ? 12 : 14,
                    weight: size == .utility ? .regular : .medium
                )
            )
            symbolImageKey = (symbolName, title, size)
        }

        invalidateIntrinsicContentSize()
        needsLayout = true
        updateAppearance()
    }

    /// Swaps only the trailing text (the meeting button's live timer) and
    /// re-lays out this row, so the once-a-second tick doesn't rebuild the
    /// whole popover.
    func updateTrailingText(_ text: String) {
        guard text != fullTrailingText else { return }
        fullTrailingText = text
        let value = text.trimmingCharacters(in: .whitespaces)
        setAccessibilityValue(value.isEmpty ? nil : value)
        trailingLabel.stringValue = text
        trailingLabel.isHidden = text.isEmpty
        needsLayout = true
    }

    func setAutomationIdentifier(_ rawValue: String) {
        identifier = NSUserInterfaceItemIdentifier(rawValue)
        setAccessibilityIdentifier(rawValue)
    }

    func setAutomationIdentifier(_ id: MenuBarAutomationID) {
        setAutomationIdentifier(id.rawValue)
    }

    private func setupViews() {
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityEnabled(isEnabled)

        wantsLayer = true
        layer?.cornerRadius = MenuTokens.cardCornerRadius
        layer?.cornerCurve = .continuous

        addSubview(symbolWellView)

        // Symbols draw at their natural size (see `layoutSymbol(centeredIn:)`).
        symbolView.imageScaling = .scaleNone
        symbolWellView.addSubview(symbolView)

        titleLabel.textColor = MenuTokens.textPrimaryNS
        // Truncate with an ellipsis, never clip mid-glyph.
        titleLabel.lineBreakMode = .byTruncatingTail
        addSubview(titleLabel)

        detailLabel.textColor = MenuTokens.textSecondaryNS
        detailLabel.lineBreakMode = .byTruncatingTail
        addSubview(detailLabel)

        trailingLabel.textColor = MenuTokens.textMutedNS
        trailingLabel.alignment = .right
        trailingLabel.lineBreakMode = .byTruncatingTail
        addSubview(trailingLabel)

        updateAppearance()
    }

    private func updateAppearance(animated: Bool = false) {
        let backgroundColor: NSColor
        let iconTint: NSColor
        let titleColor: NSColor
        let detailColor: NSColor
        let trailingColor: NSColor

        if !isEnabled {
            // A disabled row often says what it is waiting on ("Restart to
            // Update / After this recording finishes"), so it stays readable:
            // secondary text, no extra fade on top. Only a button keeps a
            // faint fill; a flat row stays flat so it doesn't read as a box.
            backgroundColor = isFilledButton ? MenuTokens.flatRowDisabledNS : .clear
            iconTint = MenuTokens.textMutedNS
            titleColor = MenuTokens.textSecondaryNS
            detailColor = MenuTokens.textSecondaryNS
            trailingColor = MenuTokens.textMutedNS
        } else if isFilledButton {
            // Filled buttons are the primary look: ink fill, paper text.
            // Hover and press only soften the ink.
            let fillAlpha: CGFloat = isPressing ? 0.78 : (isHovering ? 0.88 : 1)
            backgroundColor = MenuTokens.buttonBackgroundNS.withAlphaComponent(fillAlpha)
            iconTint = onFillToneColor()
            titleColor = MenuTokens.buttonTextNS
            detailColor = MenuTokens.buttonTextNS
            trailingColor = MenuTokens.buttonTextNS
        } else if isPressing {
            backgroundColor = MenuTokens.flatRowPressedNS
            iconTint = toneColors().pressed
            titleColor = MenuTokens.textPrimaryNS
            detailColor = MenuTokens.textSecondaryNS
            trailingColor = MenuTokens.textSecondaryNS
        } else if isHovering {
            backgroundColor = MenuTokens.flatRowHoverNS
            iconTint = toneColors().pressed
            titleColor = MenuTokens.textPrimaryNS
            detailColor = MenuTokens.textSecondaryNS
            trailingColor = MenuTokens.textSecondaryNS
        } else {
            backgroundColor = .clear
            iconTint = toneColors().normal
            titleColor = MenuTokens.textPrimaryNS
            detailColor = MenuTokens.textSecondaryNS
            trailingColor = MenuTokens.textMutedNS
        }

        setLayerBackground(menuResolvedCGColor(backgroundColor), animated: animated)
        layer?.borderWidth = 0
        symbolView.contentTintColor = iconTint
        titleLabel.textColor = titleColor
        detailLabel.textColor = detailColor
        trailingLabel.textColor = trailingColor
    }

    private var isFilledButton: Bool { rowSize == .button || restsFilled }

    /// The tone mark on an ink-filled button. The fill flips light and dark
    /// against the popover, so the hue flips with it and keeps its contrast.
    private func onFillToneColor() -> NSColor {
        switch rowTone {
        case .standard:
            return MenuTokens.buttonTextNS
        case .warning:
            return MenuTokens.statusOrangeOnFillNS
        case .recording:
            return MenuTokens.statusRecordingOnFillNS
        }
    }

    private func toneColors() -> (normal: NSColor, pressed: NSColor) {
        switch rowTone {
        case .standard:
            return (MenuTokens.textSecondaryNS, MenuTokens.textPrimaryNS)
        case .warning:
            return (MenuTokens.statusOrangeNS, MenuTokens.statusOrangeNS)
        case .recording:
            return (MenuTokens.statusRecordingNS, MenuTokens.statusRecordingNS)
        }
    }

    override func layout() {
        super.layout()

        if rowSize == .button {
            layoutButton()
            return
        }

        let hasDetail = !detailLabel.isHidden
        // Icon and text columns line up with the Record and Dictate buttons
        // above: the icon well is the button's 14 pt glyph slot, and text
        // starts where the button titles do.
        let padX = Self.buttonPadX
        let iconWidth = Self.buttonSymbolSize
        let trailingWidth: CGFloat = trailingLabel.isHidden ? 0 : (rowSize == .primary ? 76 : 64)
        let trailingSpacing: CGFloat = trailingWidth > 0 ? 8 : 0
        let contentWidth = bounds.width - (padX * 2) - iconWidth - Self.buttonIconGap - trailingWidth - trailingSpacing
        let textWidth = max(CGFloat(0), contentWidth)

        updateTypography()

        let iconSlot = NSRect(x: padX, y: floor((bounds.height - iconWidth) / 2), width: iconWidth, height: iconWidth)
        layoutSymbol(centeredIn: iconSlot)

        // Line heights come from the fonts (title 13, detail and trailing 11),
        // so the text never clips when a role's size changes. Two lines fit
        // the 40/42 pt rows: about 16 + 1 + 14.
        let textX = iconSlot.maxX + Self.buttonIconGap
        let titleHeight = Self.lineHeight(of: titleLabel)
        let trailingHeight = Self.lineHeight(of: trailingLabel)
        if !hasDetail {
            let centeredY = floor((bounds.height - titleHeight) / 2)
            titleLabel.frame = NSRect(x: textX, y: centeredY, width: textWidth, height: titleHeight)
            detailLabel.frame = .zero
        } else {
            let detailHeight = Self.lineHeight(of: detailLabel)
            let textBlockHeight = titleHeight + 1 + detailHeight
            let titleY = max(0, floor((bounds.height - textBlockHeight) / 2))
            titleLabel.frame = NSRect(x: textX, y: titleY, width: textWidth, height: titleHeight)
            detailLabel.frame = NSRect(x: textX, y: titleLabel.frame.maxY + 1, width: textWidth, height: detailHeight)
        }

        if trailingWidth > 0 {
            let trailingX = bounds.width - padX - trailingWidth
            // Trailing text sits on the title's baseline row.
            let trailingY = titleLabel.frame.minY + floor((titleHeight - trailingHeight) / 2) + 1
            trailingLabel.frame = NSRect(x: trailingX, y: trailingY, width: trailingWidth, height: trailingHeight)
        }
    }

    private static let buttonPadX: CGFloat = 10
    private static let buttonSymbolSize: CGFloat = 14
    private static let buttonIconGap: CGFloat = 6

    private func layoutButton() {
        updateTypography()
        detailLabel.frame = .zero

        let padX = Self.buttonPadX
        let symbolSize = Self.buttonSymbolSize
        let gap = Self.buttonIconGap
        let iconSlot = NSRect(x: padX, y: floor((bounds.height - symbolSize) / 2), width: symbolSize, height: symbolSize)
        layoutSymbol(centeredIn: iconSlot)

        let textX = iconSlot.maxX + gap
        let available = max(0, bounds.width - textX - padX)
        let titleWidth = Self.drawnWidth(of: titleLabel)
        // The shortcut shows only when it fits beside the title; otherwise
        // it stays in the Settings editor.
        let trimmed = fullTrailingText.trimmingCharacters(in: .whitespaces)
        trailingLabel.stringValue = trimmed
        let trailingWidth = Self.drawnWidth(of: trailingLabel)
        if trimmed.isEmpty || titleWidth + gap + trailingWidth > available {
            trailingLabel.stringValue = ""
        }
        let showsTrailing = !trailingLabel.stringValue.isEmpty
        trailingLabel.isHidden = !showsTrailing

        let titleHeight = Self.lineHeight(of: titleLabel)
        let trailingHeight = Self.lineHeight(of: trailingLabel)
        let titleY = floor((bounds.height - titleHeight) / 2)
        titleLabel.frame = NSRect(x: textX, y: titleY, width: min(titleWidth, available), height: titleHeight)
        if showsTrailing {
            trailingLabel.frame = NSRect(
                x: bounds.width - padX - trailingWidth,
                y: floor((bounds.height - trailingHeight) / 2),
                width: trailingWidth,
                height: trailingHeight
            )
        } else {
            trailingLabel.frame = .zero
        }
    }

    /// Centers the symbol at its natural size on the icon slot. Squeezing it
    /// into a point-size square shrank wide glyphs more than narrow ones, so
    /// they read at uneven sizes. The slot still sets where the text starts,
    /// so the columns line up as before; the invisible well just grows to
    /// fit the glyph.
    private func layoutSymbol(centeredIn slot: NSRect) {
        let natural = symbolView.image?.size ?? slot.size
        let width = ceil(natural.width)
        let height = ceil(natural.height)
        symbolWellView.frame = NSRect(
            x: floor(slot.midX - width / 2),
            y: floor(slot.midY - height / 2),
            width: width,
            height: height
        )
        symbolView.frame = symbolWellView.bounds
    }

    /// One line of a label's font, rounded up, so frames never clip
    /// descenders.
    private static func lineHeight(of label: NSTextField) -> CGFloat {
        guard let font = label.font else { return 16 }
        return ceil(font.ascender - font.descender + font.leading)
    }

    /// The width a label's cell actually draws. On macOS 26 a label's
    /// `intrinsicContentSize` leaves out the cell's 2 pt side insets, so a
    /// frame sized to it clips the last glyph ("Recor", "⌥" cut in half).
    private static func drawnWidth(of label: NSTextField) -> CGFloat {
        guard !label.stringValue.isEmpty else { return 0 }
        let cellWidth = label.cell?.cellSize.width ?? 0
        return ceil(max(cellWidth, label.intrinsicContentSize.width))
    }

    private func updateTypography() {
        switch rowSize {
        case .button:
            titleLabel.font = MenuTokens.Font.rowTitlePrimary
            detailLabel.font = MenuTokens.Font.rowDetail
            trailingLabel.font = MenuTokens.Font.rowTrailingUtility
        case .primary:
            titleLabel.font = MenuTokens.Font.rowTitlePrimary
            detailLabel.font = MenuTokens.Font.rowDetail
            trailingLabel.font = MenuTokens.Font.rowTrailingPrimary
        case .utility:
            titleLabel.font = MenuTokens.Font.rowTitleUtility
            detailLabel.font = MenuTokens.Font.rowDetail
            trailingLabel.font = MenuTokens.Font.rowTrailingUtility
        }
    }

    private func resolvedHeight() -> CGFloat {
        let hasDetail = !detailLabel.stringValue.isEmpty
        switch rowSize {
        case .primary:
            return hasDetail ? MenuTokens.compactActionRowHeight : MenuTokens.minimumHitTargetSize
        case .utility:
            return hasDetail ? MenuTokens.utilityActionRowHeight : MenuTokens.minimumHitTargetSize
        case .button:
            return MenuTokens.minimumHitTargetSize
        }
    }

    private func setLayerBackground(_ color: CGColor, animated: Bool) {
        guard let layer else { return }
        let duration = AccessibilityDisplayPolicy.motionDuration(0.12)
        if animated, duration > 0 {
            let fade = CABasicAnimation(keyPath: "backgroundColor")
            fade.fromValue = layer.presentation()?.backgroundColor ?? layer.backgroundColor
            fade.toValue = color
            fade.duration = duration
            layer.add(fade, forKey: "backgroundFade")
        } else {
            // A press (or a Reduce Motion change) snaps: drop a hover fade
            // still in flight so it doesn't keep easing over the new color.
            layer.removeAnimation(forKey: "backgroundFade")
        }
        layer.backgroundColor = color
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func resetInteraction() {
        isHovering = false
        isPressing = false
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        resetInteraction()
        super.viewWillMove(toWindow: newWindow)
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
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard isEnabled else { return }
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled, !isHidden else { return }
        isHovering = true
        onHoverStart?()
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        isPressing = false
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, !isHidden else { return }
        isPressing = true
        onPressStart?()
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        defer { isPressing = false }
        guard isEnabled, !isHidden, inside else { return }
        onPress?()
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled, !isHidden else { return false }
        // Answer the accessibility press first, then act. A row that opens a
        // window or closes the popover would otherwise hold the caller past
        // its accessibility timeout, so VoiceOver and the UI smoke would see
        // a failed press even though the action ran.
        let action = onPress
        DispatchQueue.main.async { action?() }
        return true
    }

    // MARK: - Keyboard focus

    // Rows are real controls, so they join the popover's key-view loop and stay
    // reachable by keyboard. An enabled, visible row can take focus; a disabled
    // or hidden one is skipped so Tab never lands on a dead control.
    override var acceptsFirstResponder: Bool { isEnabled && !isHidden }

    override var canBecomeKeyView: Bool { acceptsFirstResponder }

    override func keyDown(with event: NSEvent) {
        // Space (49) and Return / keypad Enter (36 / 76) activate the focused row,
        // matching how AppKit buttons respond to keyboard activation.
        if isEnabled, !isHidden, event.keyCode == 49 || event.keyCode == 36 || event.keyCode == 76 {
            onPress?()
            return
        }
        super.keyDown(with: event)
    }

    override func drawFocusRingMask() {
        NSBezierPath(
            roundedRect: bounds,
            xRadius: MenuTokens.cardCornerRadius,
            yRadius: MenuTokens.cardCornerRadius
        ).fill()
    }

    override var focusRingMaskBounds: NSRect { bounds }

    var smokeSnapshot: MenuBarActionRowSmokeSnapshot {
        MenuBarActionRowSmokeSnapshot(
            title: rowTitle,
            displayTitle: titleLabel.stringValue,
            detail: detailLabel.stringValue,
            toolTip: toolTip ?? "",
            trailingText: fullTrailingText,
            automationIdentifier: accessibilityIdentifier(),
            isVisible: !isHidden,
            isEnabled: isEnabled
        )
    }
}
