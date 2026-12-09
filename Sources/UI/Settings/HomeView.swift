import AppKit
import SwiftUI
import TranscriptedCore

// MARK: - Row actions

struct HomeRowMenuItem: Identifiable {
    let id = UUID()
    let title: String
    let symbolName: String
    let isEnabled: Bool
    let isDestructive: Bool
    /// Optional AX/automation hook for a single item inside the ⋯ menu. The
    /// menu button itself only carries one identifier for the whole menu, so
    /// actions that automation needs to target by name (Rename) set this.
    let automationIdentifier: String?
    /// A check mark beside the title (Keep audio on).
    let isChecked: Bool
    /// Menu line, Option-alternate of the line above, or not in the menu at
    /// all (the card's issue line shows it). See `HomeRowMenuPlacement`.
    let placement: HomeRowMenuPlacement
    let toolTip: String?
    /// A submenu's lines (Transcribe again in…), built only when the ⋯ menu
    /// opens so closed rows never pay for them. In the ⋯ menu the parent's
    /// own action is unused; as a VoiceOver row action it pops the submenu.
    let submenu: (() -> [HomeRowMenuItem])?
    let action: () -> Void

    init(
        title: String,
        symbolName: String,
        isEnabled: Bool = true,
        isDestructive: Bool = false,
        automationIdentifier: String? = nil,
        isChecked: Bool = false,
        placement: HomeRowMenuPlacement = .menu,
        toolTip: String? = nil,
        submenu: (() -> [HomeRowMenuItem])? = nil,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.symbolName = symbolName
        self.isEnabled = isEnabled
        self.isDestructive = isDestructive
        self.automationIdentifier = automationIdentifier
        self.isChecked = isChecked
        self.placement = placement
        self.toolTip = toolTip
        self.submenu = submenu
        self.action = action
    }
}

struct HomeRowActionButtons: View {
    let isCopied: Bool
    let onCopy: () -> Void
    let menuItems: [HomeRowMenuItem]
    var leadingAccessory: AnyView? = nil
    /// Page-scoped so AX/automation can tell the Home meeting row's Copy
    /// apart from the Dictations row's Copy.
    var copyAutomationIdentifier = "transcripted.home.row.copy"

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 4) {
            if let leadingAccessory {
                leadingAccessory
            }

            iconButton(
                systemName: isCopied ? "checkmark" : "square.on.square",
                help: isCopied ? "Copied" : "Copy",
                action: onCopy
            )

            if !menuItems.isEmpty {
                HomeRowMoreMenuButton(items: menuItems)
                    .frame(width: HomeHitTarget.minimum, height: HomeHitTarget.minimum)
                    .help("More options")
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isCopied)
    }

    private func iconButton(systemName: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(DesignTokens.IconSize.control.font(weight: .medium))
                .foregroundStyle(.secondary)
                // Copy flips to a check; the row's copied state animates it.
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(HomeCompactIconButtonStyle())
        .help(help)
        .accessibilityLabel(Text(help))
        .accessibilityIdentifier(copyAutomationIdentifier)
    }
}

struct HomeRowMoreMenuButton: NSViewRepresentable {
    let items: [HomeRowMenuItem]
    var automationIdentifier = "transcripted.home.row.more"

    func makeCoordinator() -> Coordinator {
        Coordinator(items: items)
    }

    func makeNSView(context: Context) -> NSButton {
        let button = HoverMenuButton()
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.image = NSImage(
            systemSymbolName: "ellipsis",
            accessibilityDescription: "More options"
        )
        button.contentTintColor = .secondaryLabelColor
        button.target = context.coordinator
        button.retainedActionTarget = context.coordinator
        button.action = #selector(Coordinator.showMenu(_:))
        button.setButtonType(.momentaryChange)
        button.setAccessibilityLabel("More options")
        button.identifier = NSUserInterfaceItemIdentifier(automationIdentifier)
        button.setAccessibilityIdentifier(automationIdentifier)
        button.wantsLayer = true
        button.layer?.cornerRadius = LibraryTokens.radiusControl
        button.layer?.cornerCurve = .continuous
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.items = items
        if let hoverButton = button as? HoverMenuButton {
            hoverButton.retainedActionTarget = context.coordinator
        }
        button.target = context.coordinator
        // An AppKit button doesn't follow SwiftUI's `.disabled` on its own:
        // read it here so a hidden ⋯ (closed, unhovered card) also leaves
        // the key-view loop and the accessibility tree.
        let swiftUIEnabled = context.environment.isEnabled
        button.isEnabled = !items.isEmpty && swiftUIEnabled
        button.refusesFirstResponder = !swiftUIEnabled
        button.setAccessibilityElement(swiftUIEnabled)
        button.identifier = NSUserInterfaceItemIdentifier(automationIdentifier)
        button.setAccessibilityIdentifier(automationIdentifier)
    }

    final class Coordinator: NSObject {
        var items: [HomeRowMenuItem]

        init(items: [HomeRowMenuItem]) {
            self.items = items
        }

        @MainActor @objc func showMenu(_ sender: NSButton) {
            let menu = NSMenu()
            // Without this, AppKit auto-enables every item whose target responds
            // to the action, overriding the per-item isEnabled set below.
            menu.autoenablesItems = false
            // Which lines, in what order, with which separator: the same
            // function the menu tests check.
            let lines = HomeRowMenuPolicy.menuLines(items, placement: \.placement, isDestructive: \.isDestructive)
            for line in lines {
                let item = line.item
                if line.separatorBefore {
                    menu.addItem(.separator())
                }
                let menuItem = ClosureMenuItem(menuItem: item)
                // No key equivalents here; an empty mask lets an Option
                // alternate pair with the line above it.
                menuItem.keyEquivalentModifierMask = []
                if line.isOptionAlternate {
                    menuItem.isAlternate = true
                    menuItem.keyEquivalentModifierMask = [.option]
                }
                if item.isChecked {
                    menuItem.state = .on
                }
                menuItem.toolTip = item.toolTip
                if let image = NSImage(systemSymbolName: item.symbolName, accessibilityDescription: item.title) {
                    image.isTemplate = true
                    menuItem.image = image.withSymbolConfiguration(
                        NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
                    )
                }
                // Destructive items (Delete) draw in ink like the rest of the
                // menu; their own confirm or undo is the safety step, and red
                // is kept for that confirm (docs/ui-tokens.md).
                if let automationIdentifier = item.automationIdentifier {
                    menuItem.identifier = NSUserInterfaceItemIdentifier(automationIdentifier)
                    menuItem.setAccessibilityIdentifier(automationIdentifier)
                }
                if let lines = item.submenu {
                    menuItem.submenu = HomeRowMoreMenuButton.submenu(lines())
                }
                menu.addItem(menuItem)
            }

            menu.popUp(
                positioning: nil,
                at: NSPoint(x: 0, y: sender.bounds.height + 2),
                in: sender
            )
        }
    }

    /// Plain lines under a parent (Transcribe again in…): the first line
    /// (Auto-detect) sits above a separator, then the rest. No icons.
    @MainActor static func submenu(_ items: [HomeRowMenuItem]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (index, item) in items.enumerated() {
            if index == 1 { menu.addItem(.separator()) }
            let menuItem = ClosureMenuItem(menuItem: item)
            menuItem.keyEquivalentModifierMask = []
            if item.isChecked { menuItem.state = .on }
            menuItem.toolTip = item.toolTip
            menu.addItem(menuItem)
        }
        return menu
    }

    /// A menu item that owns its action closure and acts as its own target.
    ///
    /// Two things have to hold for a handler to both fire *and* be able to drive
    /// SwiftUI presentation:
    ///   1. The item owns its handler instead of pointing `NSMenuItem.target` at
    ///      a separately, weakly-retained object. The `NSMenu` retains its items
    ///      for the whole `popUp` tracking loop, so the handler can't be torn
    ///      down with the SwiftUI coordinator while the menu is open. (The old
    ///      design's weak target could deallocate first, so closures silently
    ///      never fired — delete, reveal, and report all no-op'd.)
    ///   2. The handler runs on the next main-runloop turn, *after* `popUp`'s
    ///      modal tracking loop exits. A handler that mutates SwiftUI state to
    ///      present an `.alert(item:)`/`.sheet(item:)` (e.g. the Home delete
    ///      confirmation) won't present if it runs synchronously inside that
    ///      loop. The async block captures `handler` strongly, so deferring is
    ///      safe here — the dealloc trap from (1) does not reappear.
    final class ClosureMenuItem: NSMenuItem {
        private let handler: () -> Void

        init(menuItem: HomeRowMenuItem) {
            self.handler = menuItem.action
            super.init(title: menuItem.title, action: #selector(invoke), keyEquivalent: "")
            target = self
            isEnabled = menuItem.isEnabled
        }

        @available(*, unavailable)
        required init(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        @objc private func invoke() {
            guard isEnabled else { return }
            let handler = MainQueueHandler(run: self.handler)
            DispatchQueue.main.async { [handler] in handler() }
        }

        /// Carries the handler across the main-to-main hop above. `invoke` runs
        /// on main (AppKit menu action) and the block runs on `DispatchQueue.main`,
        /// so the non-Sendable closure never leaves the main thread.
        private struct MainQueueHandler: @unchecked Sendable {
            let run: () -> Void

            func callAsFunction() { run() }
        }
    }

    final class HoverMenuButton: NSButton {
        var retainedActionTarget: AnyObject?
        private var trackingAreaRef: NSTrackingArea?
        private var hoverBackgroundLayer: CALayer?
        private var isHovering = false {
            didSet { updateAppearance() }
        }

        override var isHighlighted: Bool {
            didSet { updateAppearance() }
        }

        override var isEnabled: Bool {
            didSet { updateAppearance() }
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

        override func layout() {
            super.layout()
            layoutHoverBackgroundLayer()
        }

        override func mouseEntered(with event: NSEvent) {
            guard isEnabled else { return }
            isHovering = true
        }

        override func mouseExited(with event: NSEvent) {
            isHovering = false
        }

        // Layer colors are resolved for one appearance; redo them when the
        // window flips between light and dark.
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateAppearance()
        }

        /// The same hover recipe as the SwiftUI Copy button beside it
        /// (`HomeCompactIconButtonStyle`): `fill` on hover, `fillStrong`
        /// while pressed, at the control radius, no stroke.
        private func updateAppearance() {
            layoutHoverBackgroundLayer()
            guard isEnabled else {
                layer?.backgroundColor = NSColor.clear.cgColor
                hoverBackgroundLayer?.backgroundColor = NSColor.clear.cgColor
                alphaValue = 0.55
                return
            }

            alphaValue = 1
            let color: NSColor
            if isHighlighted {
                color = DesignTokens.NS.fillStrong
            } else if isHovering {
                color = DesignTokens.NS.fill
            } else {
                color = .clear
            }
            layer?.backgroundColor = NSColor.clear.cgColor
            hoverBackgroundLayer?.backgroundColor = menuResolvedCGColor(color)
        }

        private func layoutHoverBackgroundLayer() {
            guard wantsLayer, let layer else { return }
            let backgroundLayer: CALayer
            if let hoverBackgroundLayer {
                backgroundLayer = hoverBackgroundLayer
            } else {
                let createdLayer = CALayer()
                createdLayer.cornerRadius = LibraryTokens.radiusControl
                createdLayer.cornerCurve = .continuous
                layer.insertSublayer(createdLayer, at: 0)
                hoverBackgroundLayer = createdLayer
                backgroundLayer = createdLayer
            }

            let size = HomeHitTarget.compactVisibleSize
            backgroundLayer.frame = CGRect(
                x: floor((bounds.width - size) / 2),
                y: floor((bounds.height - size) / 2),
                width: size,
                height: size
            )
        }
    }
}

// MARK: - Failed meeting row

/// A failed or unfinished meeting, drawn like a saved row: play (when audio
/// was kept) · title · time, with the amber status in the summary slot and a
/// quiet Try again beside it. Opening it shows the reason, the scrubber, Try
/// again, and ⋯ with Show in Finder and Delete. It opens, closes, plays and
/// takes Esc and a click on the page exactly like a saved row: the shell
/// holds one open row for both (`MeetingsPageOpenState.failedMeetingKey`).
struct HomeFailedMeetingInlineRow: View {
    let item: MeetingSessionController.FailedMeetingItem
    let canRetry: Bool
    let retryUnavailableReason: String?
    let onRetry: () -> Void
    let onRevealAudio: () -> Void
    let onClear: () -> Void
    /// Kept audio playback for the failed capture (the row is the only
    /// surface for it since the failed-meetings card was retired). `nil`
    /// hides the control.
    var audioAttachment: MeetingAudioAttachment? = nil
    var isOpen: Bool = false
    /// The day header above it, for VoiceOver (the section's own text).
    var dayHeader: String = ""
    var clock: MeetingsPageClock = .current()
    /// False while search has keyboard focus (Esc clears the search there).
    var escapeClosesCard: Bool = true
    var onToggleOpen: () -> Void = {}
    /// Esc: closes the card and stops its audio, like a saved card.
    var onCollapse: () -> Void = {}
    /// Click outside the card: folds the card without stopping playback.
    var onOutsideCollapse: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    private typealias Layout = HomeMeetingRowLayout
    private typealias P = HomeMeetingCardPresentation
    private static let openedTopInset: CGFloat = 16

    private var timeText: String {
        P.timeText(for: item.timestamp, clock: clock)
    }

    var body: some View {
        let presentation = inlinePresentation
        let slot = P.failedSlot(presentation, isRetrying: item.isRetrying)
        VStack(alignment: .leading, spacing: 0) {
            header(slot: slot)
            if isOpen {
                openedBody(presentation: presentation)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, Layout.cardPadding)
        .background {
            if isOpen {
                HomeMeetingOutsideClickMonitor(
                    isActive: isOpen,
                    onOutsideClick: onOutsideCollapse ?? onCollapse
                )
                Button(action: onCollapse) { EmptyView() }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    .disabled(!escapeClosesCard)
                    .opacity(0)
                    .accessibilityHidden(true)
            }
        }
        .homeMeetingRowSurface(isOpen: isOpen, horizontalPadding: 0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: isOpen)
        .help(item.detail)
        .accessibilityElement(children: .contain)
        .modifier(HomeMeetingMenuAccessibilityActions(items: menuItems))
        .accessibilityIdentifier("transcripted.home.failed-meeting.row")
    }

    private func rowAccessibility(slot: P.Slot) -> P.FailedRowAccessibility {
        P.failedRowAccessibility(
            title: item.title,
            dayHeader: dayHeader.isEmpty ? P.dayHeader(for: item.timestamp, clock: clock) : dayHeader,
            time: timeText,
            slot: slot,
            retryIsEnabled: !rowActions.retryDisabled
        )
    }

    // MARK: Header (closed row and opened header)

    /// The row's words and its controls side by side: the open/close button
    /// sits behind the words, and Try again and play are their own buttons
    /// in front of it, so VoiceOver and Tab reach each one and a click on Try
    /// again never opens the row. The same open/close button serves the
    /// closed row and the opened header, so keyboard focus stays put.
    private func header(slot: P.Slot) -> some View {
        let accessibility = rowAccessibility(slot: slot)
        return HStack(alignment: .top, spacing: Layout.columnGap) {
            headerContent(slot: slot)
                .padding(.top, isOpen ? Self.openedTopInset : Layout.rowPadding)
                .padding(.bottom, isOpen ? 0 : Layout.rowPadding)
                .background {
                    Button(action: onToggleOpen) {
                        Color.clear.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { isHovering = $0 }
                    .help(isOpen ? "Close" : "")
                    .homeMeetingRowKeys(onToggleOpen)
                    .accessibilityLabel(Text(accessibility.label))
                    .accessibilityValue(Text(isOpen ? "" : accessibility.value))
                    .accessibilityHint(Text(isOpen ? "Closes the meeting" : "Opens the meeting"))
                    .modifier(FailedRowRetryAccessibilityAction(isOffered: !isOpen && accessibility.actionNames.contains("Try again"), action: onRetry))
                }
                .overlay(alignment: isOpen ? .topLeading : .leading) {
                    if let audioAttachment {
                        HomeMeetingPlayButton(
                            audio: audioAttachment,
                            look: isOpen ? .filled : .outline,
                            automationIdentifier: "transcripted.home.failed-meeting.play-audio"
                        )
                        .padding(.top, isOpen ? Self.openedTopInset : 0)
                    }
                }

            if isOpen {
                // A full 40 pt target, centered where the 28 x 24 one was
                // (title line), overhanging instead of pushing the header.
                HomeRowMoreMenuButton(items: menuItems, automationIdentifier: "transcripted.home.failed-meeting.more")
                    .frame(width: HomeHitTarget.minimum, height: HomeHitTarget.minimum)
                    .padding(.top, Self.openedTopInset - 10)
                    .padding(.horizontal, -(HomeHitTarget.minimum - 28) / 2)
                    .help("More options")
            }
        }
    }

    /// The words, drawn over the row button without catching its clicks.
    @ViewBuilder
    private func headerContent(slot: P.Slot) -> some View {
        if isOpen {
            HStack(alignment: .top, spacing: Layout.columnGap) {
                Color.clear.frame(width: Layout.playColumn, height: Layout.playColumn)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .textRole(.heading)
                        .foregroundStyle(LibraryTokens.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(timeText)
                        .font(LibraryTokens.meta)
                        .monospacedDigit()
                        .foregroundStyle(LibraryTokens.ink2)
                }
                .rowWords()
                Spacer(minLength: 8)
            }
        } else {
            HStack(alignment: .center, spacing: Layout.columnGap) {
                Color.clear.frame(width: Layout.playColumn, height: Layout.playColumn)
                HStack(alignment: .firstTextBaseline, spacing: Layout.columnGap) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                            .font(TextRole.body.font(weight: .semibold))
                            .foregroundStyle(LibraryTokens.ink)
                            .underline(isHovering, color: LibraryTokens.ink3)
                            .lineLimit(1)
                            .rowWords()
                        slotLine(slot)
                    }
                    Spacer(minLength: 8)
                    Text(timeText)
                        .font(LibraryTokens.meta)
                        .monospacedDigit()
                        .foregroundStyle(LibraryTokens.ink3)
                        .lineLimit(1)
                        .rowWords()
                }
            }
        }
    }

    /// The amber status, and Try again beside it as its own button.
    @ViewBuilder
    private func slotLine(_ slot: P.Slot) -> some View {
        if case .problem(let text, let actionTitle?) = slot {
            HStack(spacing: 10) {
                HomeMeetingSlotText(slot: .problem(text, actionTitle: nil))
                    .rowWords()
                Button(actionTitle, action: onRetry)
                    .buttonStyle(.transcriptedQuiet)
                    .controlSize(.small)
                    .disabled(rowActions.retryDisabled)
                    .help(retryHelp)
                    .accessibilityIdentifier("transcripted.home.failed-meeting.retry")
            }
            .font(LibraryTokens.body)
        } else {
            HomeMeetingSlotText(slot: slot)
                .rowWords()
        }
    }

    private func openedBody(presentation: HomeFailedMeetingInlinePresentation) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let audioAttachment {
                HomeMeetingScrubber(audio: audioAttachment, fallbackDuration: nil)
                    .padding(.top, 12)
                    .padding(.bottom, 16)
            } else {
                Spacer().frame(height: 14)
            }
            issueLine(presentation: presentation)
            if presentation.canShowRetryAction {
                Button(item.isRetrying ? "Retrying…" : "Try again", action: onRetry)
                    .buttonStyle(.transcriptedSecondary)
                    .controlSize(.small)
                    .disabled(rowActions.retryDisabled)
                    .help(retryHelp)
                    .padding(.top, 10)
            }
        }
        .padding(.leading, Layout.bodyIndent)
        .padding(.bottom, 16)
    }

    /// Show in Finder (the kept audio) and Delete.
    private var menuItems: [HomeRowMenuItem] {
        var items: [HomeRowMenuItem] = []
        if rowActions.showsRevealAudio {
            items.append(HomeRowMenuItem(
                title: "Show in Finder",
                symbolName: "folder",
                automationIdentifier: "transcripted.home.failed-meeting.show-audio",
                toolTip: "Show the saved audio in Finder",
                action: onRevealAudio
            ))
        }
        items.append(HomeRowMenuItem(
            title: rowActions.deleteTitle,
            symbolName: "trash",
            isEnabled: !rowActions.deleteDisabled,
            isDestructive: rowActions.deleteIsDestructive,
            action: onClear
        ))
        return items
    }

    private var inlinePresentation: HomeFailedMeetingInlinePresentation {
        HomeFailedMeetingInlinePresentation.make(
            isRetryable: item.isRetryable,
            isRetrying: item.isRetrying,
            hasAudioFiles: item.hasAudioFiles,
            detail: item.detail,
            usableAudio: item.usableAudio,
            failureKind: item.failureKind
        )
    }

    /// "Not transcribed", then why, under an opened failed meeting.
    private func issueLine(presentation: HomeFailedMeetingInlinePresentation) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if item.isRetrying {
                    ProgressView()
                        .controlSize(.mini)
                }
                Text(presentation.statusText)
                    .foregroundStyle(item.isRetrying ? LibraryTokens.ink2 : LibraryTokens.attention)
            }
            if let detail = presentation.inlineDetail {
                Text(detail)
                    .foregroundStyle(LibraryTokens.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 520, alignment: .leading)
            }
        }
        .font(LibraryTokens.body)
    }

    private var rowActions: HomeFailedMeetingRowActions {
        HomeFailedMeetingRowActions.make(item: item, canRetry: canRetry)
    }

    private var retryHelp: String {
        FailedMeetingRecoveryPresentation.retryHelp(
            canRetry: canRetry,
            retryUnavailableReason: retryUnavailableReason,
            isRetryable: item.isRetryable,
            isRetrying: item.isRetrying,
            hasAudioFiles: item.hasAudioFiles,
            usableAudio: item.usableAudio
        )
    }
}

/// "Try again" as a named action on the failed row itself.
private struct FailedRowRetryAccessibilityAction: ViewModifier {
    let isOffered: Bool
    let action: () -> Void

    func body(content: Content) -> some View {
        if isOffered {
            content.accessibilityAction(named: Text("Try again"), action)
        } else {
            content
        }
    }
}

private extension View {
    /// Words drawn over the failed row's button: clicks fall through to the
    /// button, and VoiceOver reads them from its label instead.
    func rowWords() -> some View {
        allowsHitTesting(false).accessibilityHidden(true)
    }
}

private struct HomeCompactIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> Body {
        Body(configuration: configuration)
    }

    struct Body: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovering = false

        var body: some View {
            configuration.label
                .frame(width: HomeHitTarget.compactVisibleSize, height: HomeHitTarget.compactVisibleSize)
                .background(
                    RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous)
                        .fill(backgroundColor)
                )
                .frame(width: HomeHitTarget.minimum, height: HomeHitTarget.minimum)
                .contentShape(Rectangle())
                .opacity(isEnabled ? 1 : 0.55)
                .onHover { isHovering = $0 }
        }

        /// One hover recipe with the ⋯ beside it (`HoverMenuButton`).
        private var backgroundColor: Color {
            if configuration.isPressed {
                return DesignTokens.fillStrong
            }
            if isHovering {
                return LibraryTokens.rowHover
            }
            return Color.clear
        }
    }
}

extension View {
    @ViewBuilder
    func homeAutomationIdentifier(_ identifier: String?) -> some View {
        if let identifier {
            accessibilityIdentifier(identifier)
        } else {
            self
        }
    }
}

// MARK: - Load more / failed meetings

struct HomeLoadMoreButton: View {
    let title: String
    let isLoading: Bool
    var automationIdentifier = "transcripted.home.load-more"
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        HStack {
            Spacer(minLength: 0)

            Button(action: action) {
                Text(isLoading ? "Loading\u{2026}" : title)
                    .textRole(.meta, weight: .medium)
                    .foregroundStyle(isLoading ? Color.secondary : Color.secondary.opacity(isHovering ? 1 : 0.82))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.primary.opacity(isHovering ? 0.06 : 0))
                    )
                    .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(isLoading)
            .onHover { isHovering = $0 }
            .animation(.easeOut(duration: 0.14), value: isHovering)
            .accessibilityIdentifier(automationIdentifier)

            Spacer(minLength: 0)
        }
        .padding(.top, 4)
    }
}
