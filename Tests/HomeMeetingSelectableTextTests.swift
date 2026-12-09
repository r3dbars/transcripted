import AppKit
import Foundation

@MainActor
func testHomeMeetingSelectableText() async {
    runSuite("A transcript line's text view keeps its words and wraps them") {
        let view = HomeMeetingTranscriptTextView.make()
        let text = "We deployed it to the cloud, then Maple checked the cloud dashboard again later today."
        view.apply(text: text, dimmed: true)

        assertTrue(view.textStorage != nil, "the view keeps its text storage after it is made")
        assertEqual(view.string, text, "the words are shown")
        let oneLine = view.fittingSize(forWidth: 4000)
        let wrapped = view.fittingSize(forWidth: 120)
        assertTrue(oneLine.height > 0, "a line has height")
        assertTrue(wrapped.height > oneLine.height * 2, "a narrow width wraps onto several lines")
        assertEqual(view.fittingSize(forWidth: 120), wrapped, "asking again gives the same size")
        assertEqual(
            view.accessibilityRoleDescription(),
            NSAccessibility.Role.staticText.description(with: nil),
            "VoiceOver reads the line as text, not a text entry area"
        )
    }

    runSuite("Right-clicking a word offers Fix spelling for that word") {
        let line = TranscriptLineInWindow("We deployed it to the cloud, then Maple checked the cloud dashboard.")
        let cloud = line.range(of: "cloud")
        let menu = line.view.menu(for: line.mouseDown(at: line.trailingEdgePoint(ofLastLetterIn: cloud)))
        assertEqual(line.view.selectedRange(), cloud, "a click on the right half of a word's last letter selects that word")
        assertEqual(menu?.items.first?.title, HomeMeetingTranscriptTextView.fixSpellingTitle, "the menu offers Fix spelling first")
        menu?.performActionForItem(at: 0)
        assertEqual(line.fixed, ["cloud"], "choosing it hands over the clicked word")

        let maple = line.range(of: "Maple")
        let second = line.view.menu(for: line.mouseDown(at: line.midpoint(of: maple)))
        assertEqual(line.view.selectedRange(), maple, "a click on another word moves the selection to it")
        assertEqual(fixWord(in: second), "Maple", "and Fix spelling follows the clicked word")
    }

    runSuite("A keyboard-opened menu keeps the selected word wherever the pointer is") {
        let line = TranscriptLineInWindow("We deployed it to the cloud, then Maple checked the cloud dashboard.")
        let cloud = line.range(of: "cloud")
        line.view.setSelectedRange(cloud)
        let overMaple = line.view.menu(for: line.keyDown(at: line.midpoint(of: line.range(of: "Maple"))))
        assertEqual(line.view.selectedRange(), cloud, "the selection stays on the chosen word")
        assertEqual(fixWord(in: overMaple), "cloud", "Fix spelling acts on the selected word, not the word under the pointer")

        let atCorner = line.view.menu(for: line.keyDown(at: .zero))
        assertEqual(line.view.selectedRange(), cloud, "a menu opened with the pointer outside the text keeps the selection too")
        assertEqual(fixWord(in: atCorner), "cloud", "and still offers the selected word")

        line.view.setSelectedRange(NSRange(location: 0, length: 0))
        let nothing = line.view.menu(for: line.keyDown(at: line.midpoint(of: cloud)))
        assertEqual(line.view.selectedRange().length, 0, "with nothing selected, the keyboard menu selects nothing")
        assertNil(fixWord(in: nothing), "and offers no Fix spelling")
    }

    runSuite("Right-clicking past the end of a line or on a space offers no fix and keeps the selection") {
        let line = TranscriptLineInWindow("We use cloud")
        let pastEnd = line.pointPastLineEnd()

        line.view.setSelectedRange(NSRange(location: 0, length: 0))
        let emptyMenu = line.view.menu(for: line.mouseDown(at: pastEnd))
        assertEqual(line.view.selectedRange().length, 0, "a click past the end selects nothing")
        assertNil(fixWord(in: emptyMenu), "and offers no Fix spelling for the last word")

        let we = line.range(of: "We")
        line.view.setSelectedRange(we)
        let keptMenu = line.view.menu(for: line.mouseDown(at: pastEnd))
        assertEqual(line.view.selectedRange(), we, "a click past the end leaves an existing selection alone")
        assertNil(fixWord(in: keptMenu), "and doesn't offer a fix for a word away from the click")

        let punctuated = TranscriptLineInWindow("Maple checked the cloud today.")
        let cloud = punctuated.range(of: "cloud")
        punctuated.view.setSelectedRange(cloud)
        let space = NSRange(location: NSMaxRange(cloud), length: 1)
        let spaceMenu = punctuated.view.menu(for: punctuated.mouseDown(at: punctuated.midpoint(of: space)))
        assertEqual(punctuated.view.selectedRange(), cloud, "a click on a space leaves the selection alone")
        assertNil(fixWord(in: spaceMenu), "and offers no fix")
        let endMenu = punctuated.view.menu(for: punctuated.mouseDown(at: punctuated.pointPastLineEnd()))
        assertEqual(punctuated.view.selectedRange(), cloud, "a click past a final period leaves the selection alone")
        assertNil(fixWord(in: endMenu), "and offers no fix")
    }

    runSuite("Right-clicking inside a selection keeps it, even on a space, punctuation or part of a word") {
        let line = TranscriptLineInWindow("We saw Cuban eighties films, Kubernetes, and the cloud today.")
        let phrase = line.range(of: "Cuban eighties")
        line.view.setSelectedRange(phrase)
        let spaceInPhrase = NSRange(location: phrase.location + 5, length: 1)
        let onSpace = line.view.menu(for: line.mouseDown(at: line.midpoint(of: spaceInPhrase)))
        assertEqual(line.view.selectedRange(), phrase, "a click on the space inside a selected phrase keeps the phrase")
        assertEqual(fixWord(in: onSpace), "Cuban eighties", "and offers to fix the whole phrase")

        let kubernetes = line.range(of: "Kubernetes,")
        line.view.setSelectedRange(kubernetes)
        let comma = NSRange(location: NSMaxRange(kubernetes) - 1, length: 1)
        let onComma = line.view.menu(for: line.mouseDown(at: line.midpoint(of: comma)))
        assertEqual(line.view.selectedRange(), kubernetes, "a click on punctuation inside the selection keeps it")
        assertEqual(fixWord(in: onComma), "Kubernetes", "and offers the selected word without its comma")

        let cloud = line.range(of: "cloud")
        let loud = NSRange(location: cloud.location + 1, length: 4)
        line.view.setSelectedRange(loud)
        let onPart = line.view.menu(for: line.mouseDown(at: line.midpoint(of: loud)))
        assertEqual(line.view.selectedRange(), loud, "a click inside part of a selected word keeps that part")
        assertNil(fixWord(in: onPart), "and offers no fix, since part of a word isn't a word")

        let outside = line.view.menu(for: line.mouseDown(at: line.midpoint(of: line.range(of: "films"))))
        assertEqual(line.view.selectedRange(), line.range(of: "films"), "a click on a word outside the selection selects that word")
        assertEqual(fixWord(in: outside), "films", "and offers it")
    }

    runSuite("Control-Return keeps the selection when the menu opens over a space or symbol in it") {
        // AppKit opens a keyboard menu by sending a right mouse-down at the
        // selection's middle, which can land on a space or a symbol.
        let line = TranscriptLineInWindow("We use cloud code and C++ daily.")
        let phrase = line.range(of: "cloud code")
        line.view.setSelectedRange(phrase)
        let phraseMenu = line.view.menu(for: line.mouseDown(at: line.midpoint(of: phrase)))
        assertEqual(line.view.selectedRange(), phrase, "the selected phrase stays selected")
        assertEqual(fixWord(in: phraseMenu), "cloud code", "and Fix spelling acts on it")

        let cpp = line.range(of: "C++")
        line.view.setSelectedRange(cpp)
        let cppMenu = line.view.menu(for: line.mouseDown(at: line.midpoint(of: cpp)))
        assertEqual(line.view.selectedRange(), cpp, "a selected symbol word stays selected")
        assertNotNil(fixWord(in: cppMenu), "and Fix spelling is offered for it")
    }

    runSuite("The system text menu items keep working after the menu is built") {
        let line = TranscriptLineInWindow("We deployed it to the cloud today.")
        let cloud = line.range(of: "cloud")
        var built: NSMenu?
        autoreleasepool {
            built = line.view.menu(for: line.mouseDown(at: line.midpoint(of: cloud)))
        }
        guard let menu = built else { return assertNotNil(built, "a menu is built") }
        menu.update()
        let systemItems = menu.items.filter { $0.title.hasPrefix("Look Up") || $0.title.hasPrefix("Translate") }
        for item in systemItems {
            assertNotNil(item.target, "\(item.title) still has its target once the menu is returned")
            assertTrue(item.isEnabled, "\(item.title) stays enabled")
        }
        assertFalse(
            (NSTextView.defaultMenu?.items ?? []).contains { $0.title == HomeMeetingTranscriptTextView.fixSpellingTitle },
            "Fix spelling is never added to the shared default text menu"
        )
        let again = line.view.menu(for: line.mouseDown(at: line.midpoint(of: cloud)))
        assertEqual(
            again?.items.filter { $0.title == HomeMeetingTranscriptTextView.fixSpellingTitle }.count, 1,
            "a second menu has Fix spelling once"
        )
    }

    runSuite("VoiceOver offers Fix spelling only for a whole selected word") {
        let view = HomeMeetingTranscriptTextView.make()
        var fixed: [String] = []
        view.onFixSpelling = { fixed.append($0) }
        let text = "Maple checked the cloud today."
        view.apply(text: text, dimmed: false)
        let cloud = (text as NSString).range(of: "cloud")

        view.setSelectedRange(NSRange(location: 0, length: 0))
        assertFalse(fixActionNames(view).contains(HomeMeetingTranscriptTextView.fixSpellingTitle), "nothing selected, no action")

        view.setSelectedRange(NSRange(location: cloud.location + 1, length: 3))
        assertFalse(fixActionNames(view).contains(HomeMeetingTranscriptTextView.fixSpellingTitle), "part of a word, no action")

        view.setSelectedRange(cloud)
        let action = view.accessibilityCustomActions()?.first { $0.name == HomeMeetingTranscriptTextView.fixSpellingTitle }
        assertNotNil(action, "a whole selected word gets the action")
        assertEqual(action?.handler?(), true, "the action reports it ran")
        assertEqual(fixed, ["cloud"], "and hands over the selected word")
    }

    runSuite("Undo copy never claims meetings were put back when none were") {
        let none = MisheardWordFixCopy.undone(DictionaryPastMeetingUndoResult(restoredURLs: [], keptCount: 0, busyCount: 1))
        assertFalse(none.contains("back."), "nothing restored, nothing claimed")
        assertTrue(none.contains("busy"), "it says the meeting was busy")
        let one = MisheardWordFixCopy.undone(DictionaryPastMeetingUndoResult(restoredURLs: [URL(fileURLWithPath: "/a.md")], keptCount: 0))
        assertTrue(one.hasPrefix("Put 1 meeting back."), "a restored meeting is counted")
    }
}

@MainActor
private func fixWord(in menu: NSMenu?) -> String? {
    menu?.items.first { $0.title == HomeMeetingTranscriptTextView.fixSpellingTitle }?.representedObject as? String
}

@MainActor
private func fixActionNames(_ view: HomeMeetingTranscriptTextView) -> [String] {
    (view.accessibilityCustomActions() ?? []).map(\.name)
}

/// One transcript line laid out on a single row inside an off-screen window,
/// so `menu(for:)` gets real events with real window coordinates.
@MainActor
private final class TranscriptLineInWindow {
    let view = HomeMeetingTranscriptTextView.make()
    let window: NSWindow
    var fixed: [String] = []
    private let text: String

    init(_ text: String) {
        _ = NSApplication.shared
        self.text = text
        view.apply(text: text, dimmed: false)
        let size = view.fittingSize(forWidth: 2000)
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 2000, height: size.height + 40),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSView(frame: window.contentRect(forFrameRect: window.frame))
        view.frame = NSRect(x: 0, y: 20, width: 2000, height: size.height)
        host.addSubview(view)
        window.contentView = host
        view.onFixSpelling = { [weak self] in self?.fixed.append($0) }
        if let layout = view.layoutManager, let container = view.textContainer {
            layout.ensureLayout(for: container)
        }
    }

    func range(of word: String) -> NSRange { (text as NSString).range(of: word) }

    /// The middle of the glyphs for `range`, in window coordinates.
    func midpoint(of range: NSRange) -> NSPoint {
        let rect = glyphRect(range)
        return toWindow(NSPoint(x: rect.midX, y: rect.midY))
    }

    /// A point on the right half of the last letter of `range`.
    func trailingEdgePoint(ofLastLetterIn range: NSRange) -> NSPoint {
        let rect = glyphRect(NSRange(location: NSMaxRange(range) - 1, length: 1))
        return toWindow(NSPoint(x: rect.maxX - 1, y: rect.midY))
    }

    /// 40 pt past the last glyph, on the line's middle.
    func pointPastLineEnd() -> NSPoint {
        let rect = glyphRect(NSRange(location: 0, length: (text as NSString).length))
        return toWindow(NSPoint(x: rect.maxX + 40, y: rect.midY))
    }

    func mouseDown(at point: NSPoint) -> NSEvent {
        NSEvent.mouseEvent(
            with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        )!
    }

    /// Control-Return, the keyboard way to open a context menu.
    func keyDown(at point: NSPoint) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: point, modifierFlags: .control, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        )!
    }

    private func glyphRect(_ range: NSRange) -> NSRect {
        guard let layout = view.layoutManager, let container = view.textContainer else { return .zero }
        let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        return layout.boundingRect(forGlyphRange: glyphs, in: container)
    }

    private func toWindow(_ inContainer: NSPoint) -> NSPoint {
        let origin = view.textContainerOrigin
        return view.convert(NSPoint(x: inContainer.x + origin.x, y: inContainer.y + origin.y), to: nil)
    }
}
