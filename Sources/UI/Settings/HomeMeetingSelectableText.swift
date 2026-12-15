import AppKit
import SwiftUI

/// A saved transcript's words: read-only, selectable text drawn by AppKit, so
/// the right-click menu is the system text menu plus "Fix spelling…" when the
/// selection (or the word under the click) is a word a correction could fix.
/// Over a selectable SwiftUI `Text`, AppKit shows its own text menu and a
/// SwiftUI `.contextMenu` never appears, and the selection can't be read
/// without borrowing the clipboard.
///
/// Looks like the `Text` it replaced: the body role's font, 3 pt line spacing,
/// ink (or ink at 86% when `dimmed`), wrapping to the offered width. Heights
/// are measured once per width on a shared layout stack, so SwiftUI asking
/// again during layout costs a dictionary lookup.
struct HomeMeetingSelectableText: NSViewRepresentable {
    let text: String
    var dimmed: Bool = false
    let onFixSpelling: (MisheardWordFix.Selection) -> Void

    func makeNSView(context: Context) -> HomeMeetingTranscriptTextView {
        let view = HomeMeetingTranscriptTextView.make()
        view.onFixSpelling = onFixSpelling
        view.apply(text: text, dimmed: dimmed)
        return view
    }

    func updateNSView(_ view: HomeMeetingTranscriptTextView, context: Context) {
        view.onFixSpelling = onFixSpelling
        view.apply(text: text, dimmed: dimmed)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView view: HomeMeetingTranscriptTextView,
        context: Context
    ) -> CGSize? {
        view.fittingSize(forWidth: proposal.width)
    }
}

final class HomeMeetingTranscriptTextView: NSTextView {
    var onFixSpelling: ((MisheardWordFix.Selection) -> Void)?

    /// The view owns its TextKit 1 stack. A layout manager only points back at
    /// its text storage, so a storage nobody keeps is freed at once and the
    /// view draws nothing.
    private var ownedStorage: NSTextStorage?
    private var appliedText: String?
    private var appliedDimmed: Bool?
    private var measuredSizes: [CGFloat: CGSize] = [:]

    private static let font = TextRole.body.nsFont()
    private static let paragraph: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        return style
    }()
    private static let dimmedInk = NSColor(name: nil) { appearance in
        var resolved = DesignTokens.NS.ink
        appearance.performAsCurrentDrawingAppearance {
            resolved = DesignTokens.NS.ink.usingColorSpace(.sRGB) ?? DesignTokens.NS.ink
        }
        return resolved.withAlphaComponent(resolved.alphaComponent * 0.86)
    }

    /// TextKit 1, no scroll view, no insets: the text sits where `Text` drew it.
    static func make() -> HomeMeetingTranscriptTextView {
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = true
        let layout = NSLayoutManager()
        layout.addTextContainer(container)
        let storage = NSTextStorage()
        storage.addLayoutManager(layout)
        let view = HomeMeetingTranscriptTextView(frame: .zero, textContainer: container)
        view.ownedStorage = storage
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = false
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.isAutomaticLinkDetectionEnabled = false
        view.focusRingType = .none
        return view
    }

    private static func color(dimmed: Bool) -> NSColor {
        dimmed ? dimmedInk : DesignTokens.NS.ink
    }

    private static func attributes(dimmed: Bool) -> [NSAttributedString.Key: Any] {
        [.font: font, .paragraphStyle: paragraph, .foregroundColor: color(dimmed: dimmed)]
    }

    func apply(text: String, dimmed: Bool) {
        guard text != appliedText || dimmed != appliedDimmed, let storage = textStorage else { return }
        if text != appliedText {
            storage.setAttributedString(NSAttributedString(string: text, attributes: Self.attributes(dimmed: dimmed)))
            measuredSizes.removeAll()
            appliedText = text
        } else {
            // Only the color changed (the playing line): no relayout.
            storage.addAttribute(.foregroundColor, value: Self.color(dimmed: dimmed), range: NSRange(location: 0, length: storage.length))
        }
        appliedDimmed = dimmed
    }

    /// The size for `width` (nil or infinite: one unwrapped line).
    func fittingSize(forWidth proposed: CGFloat?) -> CGSize {
        let unbounded = proposed == nil || proposed == .infinity
        let width = unbounded ? CGFloat.greatestFiniteMagnitude : max(proposed ?? 0, 1)
        if let size = measuredSizes[width] { return size }
        let used = HomeMeetingTextMeasurer.usedSize(
            of: NSAttributedString(string: appliedText ?? "", attributes: Self.attributes(dimmed: false)),
            width: width
        )
        let size = CGSize(width: unbounded ? used.width : width, height: used.height)
        if measuredSizes.count > 8 { measuredSizes.removeAll() }
        measuredSizes[width] = size
        return size
    }

    // MARK: Right-click

    static let fixSpellingTitle = "Fix spelling\u{2026}"

    override func menu(for event: NSEvent) -> NSMenu? {
        // Decide the target before AppKit sees the event, because
        // `NSTextView.menu(for:)` hit-tests the event's location (even for a
        // keyboard event) and snaps the selection to what's there. Let AppKit
        // build its menu, then put the selection back if it moved. No flag is
        // held across the call, so nothing AppKit throws can leave it stuck.
        let before = selectedRange()
        let target = menuTarget(for: event, selection: before)
        let shown = target ?? before
        if shown != before { setSelectedRange(shown) }

        let menuEvent = Self.isClick(event) ? event : eventForKeyboardMenu(event)
        // AppKit's menu is used as is, never copied: a copy's "Look Up" and
        // "Translate" point at the original items, which are freed once this
        // returns, so both would grey out.
        let menu = super.menu(for: menuEvent) ?? NSMenu()
        if selectedRange() != shown { setSelectedRange(shown) }

        guard let target, fixableSelection(in: target) != nil else { return menu }
        let item = NSMenuItem(title: Self.fixSpellingTitle, action: #selector(fixSpelling(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = NSValue(range: target)
        menu.insertItem(.separator(), at: 0)
        menu.insertItem(item, at: 0)
        return menu
    }

    /// What the menu acts on. A keyboard menu, or a click anywhere inside a
    /// non-empty selection (a space, punctuation, part of a word), acts on
    /// the selection as it is. A click on a word outside it acts on that
    /// word. A click outside it on a space, punctuation or past a line's end
    /// acts on nothing, since the person didn't point at a word.
    private func menuTarget(for event: NSEvent, selection: NSRange) -> NSRange? {
        guard Self.isClick(event) else { return selection }
        guard let index = clickedCharacterIndex(at: convert(event.locationInWindow, from: nil)) else { return nil }
        if selection.length > 0, index >= selection.location, index < NSMaxRange(selection) { return selection }
        let word = selectionRange(forProposedRange: NSRange(location: index, length: 0), granularity: .selectByWord)
        guard word.length > 0,
              (string as NSString).substring(with: word).rangeOfCharacter(from: .alphanumerics) != nil else { return nil }
        return word
    }

    private static func isClick(_ event: NSEvent) -> Bool {
        event.type == .rightMouseDown || event.type == .leftMouseDown || event.type == .otherMouseDown
    }

    /// For a keyboard menu with a selection, the system menu ("Look Up",
    /// "Translate") is built as if the selection's first letter were
    /// clicked, so its items name the selected word, not the one under the
    /// pointer. With nothing selected the event goes through as is.
    private func eventForKeyboardMenu(_ event: NSEvent) -> NSEvent {
        let selection = selectedRange()
        guard selection.length > 0, let layoutManager, let textContainer else { return event }
        let glyphs = layoutManager.glyphRange(forCharacterRange: NSRange(location: selection.location, length: 1), actualCharacterRange: nil)
        let rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
        let origin = textContainerOrigin
        let point = convert(NSPoint(x: rect.midX + origin.x, y: rect.midY + origin.y), to: nil)
        return NSEvent.mouseEvent(
            with: .rightMouseDown, location: point, modifierFlags: [], timestamp: event.timestamp,
            windowNumber: event.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ) ?? event
    }

    /// The word or words "Fix spelling…" would act on for the current
    /// selection, or nil.
    var fixableWord: String? { fixableSelection(in: selectedRange())?.word }

    private func fixableSelection(in range: NSRange) -> MisheardWordFix.Selection? {
        guard onFixSpelling != nil else { return nil }
        return MisheardWordFix.heardSelection(inLine: string, selectedRange: range)
    }

    /// The index of the character whose glyph is under `point` (this view's
    /// coordinates), or nil. Only a hit on a glyph counts (anywhere on it,
    /// including its trailing half); a click past the end of a short line
    /// hits nothing.
    private func clickedCharacterIndex(at point: NSPoint) -> Int? {
        guard let layoutManager, let textContainer, layoutManager.numberOfGlyphs > 0 else { return nil }
        let inContainer = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        let glyph = layoutManager.glyphIndex(for: inContainer, in: textContainer, fractionOfDistanceThroughGlyph: nil)
        let glyphBounds = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer)
        guard glyphBounds.contains(inContainer) else { return nil }
        return layoutManager.characterIndexForGlyph(at: glyph)
    }

    @objc private func fixSpelling(_ sender: NSMenuItem) {
        guard let range = (sender.representedObject as? NSValue)?.rangeValue,
              let selection = fixableSelection(in: range) else { return }
        onFixSpelling?(selection)
    }

    // MARK: Accessibility

    /// Read-only words, so VoiceOver says "text", not "text entry area".
    override func accessibilityRoleDescription() -> String? {
        NSAccessibility.Role.staticText.description(with: nil)
    }

    /// "Fix spelling…" for VoiceOver and keyboard users once a word is selected.
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        var actions = super.accessibilityCustomActions() ?? []
        if fixableWord != nil {
            actions.append(NSAccessibilityCustomAction(name: Self.fixSpellingTitle) { [weak self] in
                guard let self, let selection = self.fixableSelection(in: self.selectedRange()) else { return false }
                self.onFixSpelling?(selection)
                return true
            })
        }
        return actions
    }

    /// One highlighted line at a time, like the `Text` it replaced.
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { setSelectedRange(NSRange(location: selectedRange().location, length: 0)) }
        return resigned
    }
}

/// One shared TextKit stack for measuring transcript text off-screen, so a
/// size question never relays out the visible view.
@MainActor
private enum HomeMeetingTextMeasurer {
    private static let container: NSTextContainer = {
        let container = NSTextContainer(size: NSSize(width: 1, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        return container
    }()
    private static let layout: NSLayoutManager = {
        let layout = NSLayoutManager()
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        return layout
    }()
    private static let storage = NSTextStorage()

    static func usedSize(of text: NSAttributedString, width: CGFloat) -> CGSize {
        let layout = self.layout
        container.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        storage.setAttributedString(text)
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        return CGSize(width: ceil(used.width), height: ceil(used.height))
    }
}
