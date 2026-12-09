// NotchIslandSpeakerReviewControls.swift
// Small AppKit controls used by the island's speaker review
// (`NotchIslandSpeakerReviewView.swift`): the title that is also the name
// field, the invitee chips and suggestion rows under it, and the faint
// "Not a person" ×. The print, ✕ / ✓ and text buttons are in
// NotchIslandVoicePrintControls.swift.

import AppKit

// MARK: - Controls

/// The text part of a voice's title-as-name-field. Borderless and clear: the
/// surrounding `NotchIslandTitleField` draws the hover and focus looks.
/// Clicking it asks for the keyboard, since the island never has it otherwise.
@MainActor
final class NotchIslandNameField: NSTextField {
    var onFocusRequest: (() -> Void)?
    /// The field took the keyboard (true) or editing ended (false).
    var onFocusChange: ((Bool) -> Void)?

    init() {
        super.init(frame: .zero)
        isBezeled = false
        isBordered = false
        drawsBackground = false
        textColor = NotchIslandPalette.primaryText
        font = Self.titleFont
        focusRingType = .none
        cell?.usesSingleLineMode = true
        cell?.lineBreakMode = .byTruncatingTail
        setPlaceholder(alpha: 0.62)
        setAccessibilityLabel("Name this voice")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    static let titleFont = TextRole.heading.nsFont(weight: .semibold)

    /// "Who's this?" in white at `alpha` (brighter on hover, fainter while typing).
    func setPlaceholder(alpha: CGFloat) {
        placeholderAttributedString = NSAttributedString(
            string: "Who\u{2019}s this?",
            attributes: [
                .foregroundColor: NSColor(white: 1, alpha: alpha),
                .font: Self.titleFont,
            ]
        )
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        onFocusRequest?()
        window?.makeKey()
        super.mouseDown(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        onFocusRequest?()
        let became = super.becomeFirstResponder()
        if became { onFocusChange?(true) }
        return became
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        onFocusChange?(false)
    }
}

/// A voice's title that is also its name field ("Who's this?"). At rest it
/// reads like any other title; on hover a faint rounded highlight and a small
/// pencil fade in; with the keyboard it gets a thin outline. Its text lines
/// up with the other rows' titles: the highlight reaches 9 pt to the left.
@MainActor
final class NotchIslandTitleField: NSView {
    static let height: CGFloat = 30
    /// How far the highlight reaches left of the title's text.
    static let leadingBleed: CGFloat = 9

    let field = NotchIslandNameField()
    /// The small pencil shown on hover (SF `pencil`, the title's weight).
    private let pencil = NotchIslandPassThroughImageView()
    private var hoverArea: NSTrackingArea?
    private var isHovered = false
    private(set) var isFocused = false
    /// The field took or lost the keyboard.
    var onFocusChange: ((Bool) -> Void)?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.borderWidth = 1
        field.translatesAutoresizingMaskIntoConstraints = false
        pencil.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        pencil.contentTintColor = .white
        pencil.setAccessibilityElement(false)
        pencil.imageScaling = .scaleProportionallyDown
        pencil.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        addSubview(pencil)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.leadingBleed),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -30),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
            pencil.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            pencil.centerYAnchor.constraint(equalTo: centerYAnchor),
            pencil.widthAnchor.constraint(equalToConstant: 12),
            pencil.heightAnchor.constraint(equalToConstant: 12),
        ])
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // AppKit can report an end of editing in the middle of a field taking
        // the keyboard, so read the real state once the change has settled.
        field.onFocusChange = { [weak self] _ in
            DispatchQueue.main.async { self?.refreshFocus() }
        }
        updateLook(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .iBeam)
    }

    /// A click on the padding around the text still starts typing.
    override func mouseDown(with event: NSEvent) {
        field.onFocusRequest?()
        window?.makeKey()
        window?.makeFirstResponder(field)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }

    private func setHovered(_ hovered: Bool) {
        guard hovered != isHovered else { return }
        isHovered = hovered
        updateLook(animated: true)
    }

    /// The field is being edited right now: the window's field editor is
    /// first responder and is editing this field.
    func refreshFocus() {
        guard let editor = field.currentEditor() else { return setFocused(false) }
        setFocused(window?.firstResponder === editor)
    }

    private func setFocused(_ focused: Bool) {
        guard focused != isFocused else { return }
        isFocused = focused
        updateLook(animated: true)
        onFocusChange?(focused)
    }

    private func updateLook(animated: Bool) {
        let background: CGFloat = isFocused ? 0.07 : (isHovered ? 0.06 : 0)
        let border: CGFloat = isFocused ? 0.45 : 0
        field.setPlaceholder(alpha: isFocused ? 0.68 : (isHovered ? 0.9 : 0.62))
        let pencilAlpha: CGFloat = isHovered && !isFocused ? 0.7 : 0
        let apply = {
            self.layer?.backgroundColor = NSColor(white: 1, alpha: background).cgColor
            self.layer?.borderColor = NSColor(white: 1, alpha: border).cgColor
        }
        if animated, !NotchIslandPalette.reduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                context.allowsImplicitAnimation = true
                apply()
                pencil.animator().alphaValue = pencilAlpha
            }
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            apply()
            CATransaction.commit()
            pencil.alphaValue = pencilAlpha
        }
    }
}

/// A one-tap name under a focused name field: an invitee, or "Me". A click
/// doesn't take the keyboard from the field, so the field keeps its caret
/// and the chips stay put until one is picked.
@MainActor
final class NotchIslandChipButton: NSButton {
    var onPress: (() -> Void)?
    private let maximumWidth: CGFloat
    private var hoverArea: NSTrackingArea?
    private var isHovered = false {
        didSet { updateBackground() }
    }

    init(title: String, maximumWidth: CGFloat) {
        self.maximumWidth = maximumWidth
        super.init(frame: .zero)
        isBordered = false
        clipsToBounds = true
        cell?.usesSingleLineMode = true
        cell?.lineBreakMode = .byTruncatingTail
        setButtonType(.momentaryChange)
        wantsLayer = true
        layer?.cornerRadius = 13
        attributedTitle = NSAttributedString(
            string: title,
            attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor(white: 1, alpha: 0.9)]
        )
        target = self
        action = #selector(pressed)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 26).isActive = true
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityLabel(title)
        updateBackground()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: min(maximumWidth, ceil(super.intrinsicContentSize.width) + 22), height: 26)
    }

    override var acceptsFirstResponder: Bool {
        guard let type = NSApp?.currentEvent?.type else { return true }
        return ![.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(type)
    }

    override var isHighlighted: Bool {
        didSet {
            updateBackground()
            if isHighlighted != oldValue { NotchIslandButton.applyPressScale(isHighlighted, to: layer) }
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    private func updateBackground() {
        let alpha: CGFloat = isHighlighted ? 0.2 : (isHovered ? 0.16 : 0.08)
        layer?.backgroundColor = NSColor(white: 1, alpha: alpha).cgColor
    }

    @objc private func pressed() { onPress?() }
}

/// One autocomplete row under the name box.
@MainActor
final class NotchIslandSuggestionButton: NSButton {
    var onPress: (() -> Void)?
    var isHighlightedRow = false {
        didSet { layer?.backgroundColor = (isHighlightedRow ? NotchIslandPalette.buttonPlain : .clear).cgColor }
    }

    init(title: String, detail: String, width: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 34))
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 7
        self.title = ""
        target = self
        action = #selector(pressed)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: width).isActive = true
        heightAnchor.constraint(equalToConstant: 34).isActive = true
        let name = NotchIslandPalette.label(title, font: TextRole.body.nsFont(weight: .semibold), color: NotchIslandPalette.primaryText)
        let note = NotchIslandPalette.label(detail, font: TextRole.meta.nsFont(), color: NotchIslandPalette.secondaryText)
        let row = NSStackView(views: [name, NSView(), note])
        row.orientation = .horizontal
        row.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityLabel("\(title), \(detail)")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    @objc private func pressed() { onPress?() }
}

/// The small × on a voice that isn't a person. It stays faint until the
/// pointer rests on it; then a short label to its left says what it does.
/// The label is drawn by the island itself because system tooltips don't
/// show reliably over a non-activating panel.
@MainActor
final class NotchIslandDiscardControl: NSView {
    private final class Tip: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private let tip = Tip()
    private let x = NotchIslandHoverButton()
    private var showTask: Task<Void, Never>?

    init(onPress: @escaping () -> Void) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        clipsToBounds = false
        let label = NotchIslandPalette.label(
            NotchIslandSpeakerReviewPolicy.discardTooltip,
            font: TextRole.small.nsFont(weight: .medium),
            color: NotchIslandPalette.primaryText
        )
        let labelSize = label.fittingSize
        let tipWidth = ceil(labelSize.width) + 16
        let tipHeight = ceil(labelSize.height) + 8
        // The bubble overlaps the title area visually and never joins the row layout.
        tip.frame = NSRect(x: -tipWidth - 6, y: (28 - tipHeight) / 2, width: tipWidth, height: tipHeight)
        tip.wantsLayer = true
        tip.layer?.backgroundColor = NotchIslandPalette.buttonPlain.cgColor
        tip.layer?.cornerRadius = 6
        label.frame = tip.bounds.insetBy(dx: 8, dy: 4)
        tip.addSubview(label)
        tip.isHidden = true

        // The same round-capped ✕ as the print's answer button, so the two
        // discard marks match.
        x.image = NotchIslandRoundIconButton.crossImage()
        x.imagePosition = .imageOnly
        x.isBordered = false
        x.wantsLayer = true
        x.layer?.cornerRadius = 14
        x.contentTintColor = NotchIslandPalette.secondaryText
        x.frame = NSRect(x: 0, y: 0, width: 28, height: 28)
        x.onPress = onPress
        x.onHover = { [weak self] inside in self?.setHovered(inside) }
        x.setAccessibilityLabel(NotchIslandSpeakerReviewPolicy.discardTitle(discarded: false))
        x.setAccessibilityHelp(NotchIslandSpeakerReviewPolicy.discardHelp)
        addSubview(x)
        addSubview(tip)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 28),
            heightAnchor.constraint(equalToConstant: 28),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { setHovered(false) }
    }

    private func setHovered(_ inside: Bool) {
        x.layer?.backgroundColor = inside ? NotchIslandPalette.buttonPlain.cgColor : NSColor.clear.cgColor
        x.contentTintColor = inside ? NotchIslandPalette.primaryText : NotchIslandPalette.secondaryText
        showTask?.cancel()
        guard inside else {
            tip.isHidden = true
            return
        }
        // A short rest first, like a system tooltip, so passing over it is quiet.
        showTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            self?.tip.isHidden = false
        }
    }
}

/// A borderless button that reports the pointer entering and leaving it.
@MainActor
final class NotchIslandHoverButton: NSButton {
    var onPress: (() -> Void)?
    var onHover: ((Bool) -> Void)?
    private var area: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        target = self
        action = #selector(pressed)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let next = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(next)
        area = next
    }

    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    @objc private func pressed() { onPress?() }
}

/// A decorative image that never takes the click: the hover pencil sits over
/// the title field, and a press on it should reach the field and start a rename.
final class NotchIslandPassThroughImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}


/// The island scrolls only the voices. The header and actions live in the enclosing stack.
final class NotchIslandVoiceScroll: NSScrollView {
    private final class Document: NSView {
        override var isFlipped: Bool { true }
    }

    let rows = NSStackView()
    private let document = Document()
    private let rowWidth: CGFloat
    private lazy var viewportConstraint = heightAnchor.constraint(equalToConstant: 0)
    var viewportHeight: CGFloat { viewportConstraint.constant }

    init(width: CGFloat, rowSpacing: CGFloat) {
        rowWidth = width
        super.init(frame: .zero)
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = rowSpacing
        rows.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(rows)
        documentView = document
        drawsBackground = false
        hasVerticalScroller = true
        scrollerStyle = .overlay
        scrollerKnobStyle = .light
        autohidesScrollers = true
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            viewportConstraint,
            rows.topAnchor.constraint(equalTo: document.topAnchor),
            rows.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            rows.widthAnchor.constraint(equalToConstant: width),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func fit(within maximumHeight: CGFloat) {
        let height = ceil(rows.fittingSize.height)
        viewportConstraint.constant = min(height, max(0, maximumHeight))
        let size = NSSize(width: rowWidth, height: height)
        if document.frame.size != size { document.setFrameSize(size) }
        clipsOnlyWhileScrolling(height > viewportConstraint.constant)
    }

    /// A list that fits shows every row, so nothing needs clipping and a ✓'s
    /// match burst spills past the edge like anywhere else in the review.
    /// Only a list that scrolls clips to its viewport (and only then bounces).
    private func clipsOnlyWhileScrolling(_ scrolls: Bool) {
        clipsToBounds = scrolls
        contentView.clipsToBounds = scrolls
        verticalScrollElasticity = scrolls ? .automatic : .none
    }

    func reveal(_ row: NSView) {
        document.layoutSubtreeIfNeeded()
        row.scrollToVisible(row.bounds)
    }
}
