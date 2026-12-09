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
    let onFixSpelling: (String) -> Void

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
    var onFixSpelling: ((String) -> Void)?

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

    /// While true, AppKit can't move the selection: `NSTextView.menu(for:)`
    /// hit-tests the event's location (even for a keyboard event) and snaps
    /// the selection to the nearest character or word.
    private var holdsSelectionForMenu = false

    override func menu(for event: NSEvent) -> NSMenu? {
        // Decide the target before AppKit sees the event. A keyboard menu acts
        // on what's selected. A click on a word selects that word (or keeps a
        // selection the click landed inside). A click past a line's end or on
        // a space keeps the selection but offers no fix, since the person
        // didn't point at it.
        let before = selectedRange()
        let target: NSRange?
        if Self.isClick(event) {
            if let word = clickedWord(at: convert(event.locationInWindow, from: nil)) {
                let insideSelection = before.length > 0
                    && word.location >= before.location && NSMaxRange(word) <= NSMaxRange(before)
                target = insideSelection ? before : word
            } else {
                target = nil
            }
        } else {
            target = before
        }
        let shown = target ?? before
        if shown != before { setSelectedRange(shown) }

        holdsSelectionForMenu = true
        let systemMenu = super.menu(for: Self.isClick(event) ? event : eventForKeyboardMenu(event))
        holdsSelectionForMenu = false
        if selectedRange() != shown { setSelectedRange(shown) }

        let menu = (systemMenu?.copy() as? NSMenu) ?? NSMenu()
        guard let target, let word = fixableWord(in: target) else { return menu }
        let item = NSMenuItem(title: Self.fixSpellingTitle, action: #selector(fixSpelling(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = word
        menu.insertItem(.separator(), at: 0)
        menu.insertItem(item, at: 0)
        return menu
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        guard !holdsSelectionForMenu else { return }
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
    }

    override func setSelectedRange(_ charRange: NSRange, affinity: NSSelectionAffinity, stillSelecting: Bool) {
        guard !holdsSelectionForMenu else { return }
        super.setSelectedRange(charRange, affinity: affinity, stillSelecting: stillSelecting)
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

    /// The word "Fix spelling…" would act on for the current selection, or nil.
    var fixableWord: String? { fixableWord(in: selectedRange()) }

    private func fixableWord(in range: NSRange) -> String? {
        guard onFixSpelling != nil else { return nil }
        return MisheardWordFix.heardWord(inLine: string, selectedRange: range)
    }

    /// The word whose glyph is under `point` (this view's coordinates), or
    /// nil. Only a click on a glyph counts (anywhere on it, including its
    /// trailing half); a click past the end of a short line, or on a space or
    /// punctuation, hits no word.
    private func clickedWord(at point: NSPoint) -> NSRange? {
        guard let layoutManager, let textContainer, layoutManager.numberOfGlyphs > 0 else { return nil }
        let inContainer = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        let glyph = layoutManager.glyphIndex(for: inContainer, in: textContainer, fractionOfDistanceThroughGlyph: nil)
        let glyphBounds = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer)
        guard glyphBounds.contains(inContainer) else { return nil }
        let index = layoutManager.characterIndexForGlyph(at: glyph)
        let word = selectionRange(forProposedRange: NSRange(location: index, length: 0), granularity: .selectByWord)
        guard word.length > 0,
              (string as NSString).substring(with: word).rangeOfCharacter(from: .alphanumerics) != nil else { return nil }
        return word
    }

    @objc private func fixSpelling(_ sender: NSMenuItem) {
        guard let word = sender.representedObject as? String else { return }
        onFixSpelling?(word)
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
                guard let self, let word = self.fixableWord else { return false }
                self.onFixSpelling?(word)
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
