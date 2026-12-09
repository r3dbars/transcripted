// The shared panel composing dictation, meetings, call prompts and speaker review.

import AppKit
import Combine

@MainActor
final class NotchIslandController: NotchIslandCallPromptPresenting {
    var dictationActionHandler: ((NotchIslandAction) -> Void)?
    var meetingActionHandler: ((NotchIslandAction) -> Void)?
    var callActionHandler: ((NotchIslandAction) -> Void)?
    var callHoverHandler: ((Bool) -> Void)?
    /// Right-click menu while a meeting records (Discard recording…).
    var meetingMenuProvider: (() -> NSMenu?)?
    /// "Paste again" on the dictation that just landed.
    var onPasteLastDictation: ((String) -> Void)?
    /// The text of the dictation that just landed, for its actions and preview.
    var lastDictationTextProvider: (() -> String?)?
    /// The pointer entered or left the island while "Who was on this call?"
    /// is up, so its Later ring and "Everyone's named" linger can pause.
    var speakerReviewHoverHandler: ((Bool) -> Void)?
    /// "Who was on this call?" went on or off screen (a dictation, a call
    /// prompt, or the next meeting hides it), so its Later ring only runs
    /// while someone can see it.
    var speakerReviewVisibilityHandler: ((Bool) -> Void)? {
        didSet { reportedSpeakerReviewVisible = nil }
    }
    /// The call prompt went on or off screen (it waits behind a dictation),
    /// so its timeout only runs while someone can see it.
    var callVisibilityHandler: ((Bool) -> Void)? {
        didSet { reportedCallPromptVisible = nil }
    }

    private static let hoverOpenDelay: UInt64 = 120_000_000
    private static let hoverCloseDelay: UInt64 = 380_000_000
    private static let recentInsertLinger: UInt64 = 2_600_000_000
    private static let meterInterval: CFTimeInterval = 0.05

    var dictation: NotchIslandDictationContent?
    var meeting: NotchIslandMeetingContent?
    /// The meeting warning drop is the one on screen, not waiting behind a
    /// dictation message or an in-progress take. The overlay's auto-stop
    /// countdown only ticks while this is true.
    var isMeetingPromptOnScreen: Bool {
        NotchIslandPresentation.meetingPromptIsOnScreen(dictation: dictation, meeting: meeting, callPrompt: callPrompt)
    }
    private var callPrompt: NotchIslandCallPromptContent?
    private var speakerReview: NotchIslandSpeakerReviewContent?
    private var reportedSpeakerReviewVisible: Bool?
    private var reportedCallPromptVisible: Bool?
    private let keyboardFocus = NotchIslandKeyboardFocus()
    private var recentInsert: NotchIslandRecentInsert?
    private(set) var targetApp: NSRunningApplication?
    private var listeningSince: Date?
    private var live = NotchIslandLiveValues()

    private var expanded = false
    private var collapsedStickyKey: String?
    private var isHovered = false
    private var lastLayout: NotchIslandLayout?
    private var lastWingWidths: (left: CGFloat, right: CGFloat) = (0, 0)
    private var lastMeterPush: CFTimeInterval = 0

    private var panel: NotchIslandPanel?
    private(set) var islandView: NotchIslandView?
    /// The screen the island is on, kept while it is up so it never jumps.
    private var screen: NotchIslandScreenInfo?
    private(set) var isShown = false
    /// Steps the dictation waveform while a dictation listens on screen
    /// (NotchIslandController+DictationBars.swift).
    let dictationBarsClock = NotchIslandFrameClock()
    /// The target app's icon, drawn once per take (+DictationDrop.swift).
    let targetAppIconCache = NotchIslandAppIconCache()
    /// Where the finished island sits on screen (the panel can be larger
    /// while the shape springs).
    private var targetFrame: NSRect?
    private var hideGeneration = 0
    private var hideFallbackTask: Task<Void, Never>?
    private var hoverTask: Task<Void, Never>?
    private var recentInsertTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?
    private var screenObserver: NSObjectProtocol?
    private var screenSharingObserver: NSObjectProtocol?
    /// Mouse monitors while the island is up: the window lets clicks through
    /// everywhere except over the island itself, and hover is judged from
    /// the pointer instead of tracking areas on a window that may ignore it.
    private var pointerMonitors: [Any] = []
    var liveTranscriptWatch: AnyCancellable?
    var dictationPreviewWatch: AnyCancellable?

    init() {
        watchLiveTranscript()
        watchDictationPreview()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.screen = nil
                self.targetFrame = nil
                if self.isShown { self.render(animated: false) }
                // The bars' frame rate follows the screen it started on; a
                // new screen (or a new refresh rate) needs a fresh link.
                if self.dictationBarsClock.isRunning {
                    self.dictationBarsClock.stop()
                    self.updateDictationBarsClock()
                }
            }
        }
    }

    isolated deinit {
        stopPointerWatch()
        dictationBarsClock.stop()
        keyboardFocus.cancelPendingReturn()
        hideFallbackTask?.cancel()
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        if let screenSharingObserver {
            NotificationCenter.default.removeObserver(screenSharingObserver)
        }
        hoverTask?.cancel()
        recentInsertTask?.cancel()
        tickTask?.cancel()
    }

    /// True while the pointer rests on the island (holds messages and the
    /// saved meeting, like hovering the old pills did).
    var isPointerOverIsland: Bool {
        guard isShown, let frame = targetFrame else { return false }
        return NotchIslandGeometry.containsPointer(NSEvent.mouseLocation, in: frame)
    }

    /// Builds the panel and draws a sample island off-screen so the next
    /// show does not pay for window creation, fonts and symbols.
    ///
    /// Launch must not call this (`AppLaunchWindowPolicy.prewarmsIslandPanel`).
    /// `orderFront` here registers AppKit's Sidecar device cache, which then
    /// hangs the main thread on Sidecar XPC (Sentry APPLE-MACOS-3K).
    func prewarm() {
        let (panel, islandView) = ensurePanel()
        guard !isShown, !panel.isVisible else { return }
        let screen = currentScreen()
        islandView.apply(
            NotchIslandPresentation.layout(
                dictation: NotchIslandDictationContent(phase: .listening),
                meeting: nil,
                callPrompt: nil,
                recentInsert: nil,
                expanded: false
            ),
            live: live
        )
        islandView.setGeometry(screen: screen, hasDrop: false, edgeProgress: nil)
        panel.alphaValue = 0
        panel.setFrame(
            NotchIslandGeometry.envelope(screen: screen, containing: [], margin: NotchIslandMotion.springMargin),
            display: true
        )
        panel.orderFrontRegardless()
        // Compile the show-time blur at alpha 0 too, then drop it so the
        // island rests with no filter.
        islandView.prewarmBlur()
        panel.display()
        CATransaction.flush() // commit the filter so Core Image actually builds it
        panel.orderOut(nil)
        islandView.resetBlur()
        panel.alphaValue = 1
        self.screen = nil
    }

    // MARK: - Dictation

    func updateDictation(_ content: NotchIslandDictationContent?, targetApp: NSRunningApplication?) {
        let content = withLivePreview(content)
        if content?.phase == .starting || content == nil {
            listeningSince = nil
        }
        if content?.phase == .listening, listeningSince == nil {
            listeningSince = Date()
        }
        if content?.phase == .starting, recentInsert != nil {
            clearRecentInsert()
        }
        if case .loading(_, _, let progress?)? = content?.phase {
            live.loadingProgress = progress
        }
        let ended = content == nil && dictation != nil
        guard content != dictation || targetApp !== self.targetApp else { return }
        dictation = content
        self.targetApp = content == nil ? nil : targetApp
        releaseKeptDictationDropIfTakeEnded()
        if ended, recentInsert != nil {
            scheduleRecentInsertExpiry()
        }
        render()
        updateTicker()
    }

    /// The dictation landed. The island lingers on it after the "Pasted"
    /// beat so a hover can offer Copy and Paste again.
    func noteDictationInserted(title: String) {
        recentInsertTask?.cancel()
        recentInsertTask = nil
        recentInsert = NotchIslandRecentInsert(title: title, text: lastDictationTextProvider?())
        if let text = recentInsert?.text { islandView?.dictationPreviewView?.showFinal(text) }
        if dictation == nil {
            scheduleRecentInsertExpiry()
            render()
        }
    }

    // MARK: - Meetings

    func updateMeeting(_ content: NotchIslandMeetingContent?) {
        var content = content
        let showsTranscript = Self.showsLiveTranscript(content)
        content?.showsLiveTranscript = showsTranscript
        switch NotchIslandPresentation.meetingUpdate(from: meeting, to: content) {
        case .unchanged:
            return
        case .durationOnly:
            // The once-a-second clock tick: the layout never reads the
            // duration, so refresh the timer text instead of rebuilding.
            // refreshLive still renders if a wing needs room for a digit.
            meeting = content
            live.meetingElapsed = content?.duration ?? 0
            // A full render re-reads this each time; keep the Settings
            // switch applying within a tick on this path too.
            if isShown { panel?.applyScreenSharingPreference() }
            refreshLive()
            return
        case .full:
            break
        }
        // The view must exist before a drop-down asks for it, or the first
        // hover would draw the quiet strip instead.
        if showsTranscript { ensureLiveTranscriptView() }
        meeting = content
        if !showsTranscript { releaseLiveTranscriptViewIfRecordingEnded() }
        live.meetingElapsed = content?.duration ?? 0
        if case .transcribing(let progress, _)? = content?.phase {
            live.transcriptionProgress = progress ?? 0
        }
        render()
    }

    func updateMeetingLevels(mic: Float, system: Float) {
        guard isShown, meeting?.isRecording == true else { return }
        // Mic and call levels arrive as separate ticks; one push per beat
        // keeps the lanes scrolling at a steady pace.
        let now = CACurrentMediaTime()
        guard now - lastMeterPush >= Self.meterInterval else { return }
        lastMeterPush = now
        islandView?.pushMeetingLevels(mic: mic, system: system)
    }

    // MARK: - Call prompt

    func updateCallPrompt(_ content: NotchIslandCallPromptContent?) {
        if let content {
            live.callSecondsLeft = content.secondsLeft
        }
        guard content != nil || callPrompt != nil else { return }
        callPrompt = content
        render(refreshCallPrompt: content != nil)
    }

    func updateCallPromptSeconds(_ secondsLeft: Int) {
        guard callPrompt != nil else { return }
        live.callSecondsLeft = secondsLeft
        refreshLive()
    }

    // MARK: - Speaker review

    /// Shows (or with nil, takes down) "Who was on this call?". The view is
    /// owned by the review's presenter and kept alive across drop-down
    /// rebuilds so typing and playback carry on.
    func showSpeakerReview(_ content: NotchIslandSpeakerReviewContent?, view: NSView?) {
        let (_, islandView) = ensurePanel()
        if content?.reviewID != speakerReview?.reviewID {
            keyboardFocus.returnKeyboardIfHeld(panel)
        }
        speakerReview = content
        islandView.speakerReviewView = content == nil ? nil : view
        (view as? NotchIslandSpeakerReviewView)?.onEndedKeyboardEditing = { [weak self] in
            self?.scheduleKeyboardReturn()
        }
        render()
    }

    private func reportSpeakerReviewVisibility(_ visible: Bool) {
        guard reportedSpeakerReviewVisible != visible else { return }
        reportedSpeakerReviewVisible = visible
        speakerReviewVisibilityHandler?(visible)
    }

    private func reportCallPromptVisibility() {
        guard callPrompt != nil else {
            // The next prompt reports afresh.
            reportedCallPromptVisible = nil
            return
        }
        let visible = NotchIslandPresentation.callPromptIsOnScreen(dictation: dictation, callPrompt: callPrompt)
        guard reportedCallPromptVisible != visible else { return }
        reportedCallPromptVisible = visible
        callVisibilityHandler?(visible)
    }

    /// The review's rows grew or shrank.
    func speakerReviewLayoutChanged() {
        guard isShown, speakerReview != nil else { return }
        render()
    }

    func makeKeyForTyping() {
        keyboardFocus.takeKeyboard(panel)
    }

    private func scheduleKeyboardReturn() {
        keyboardFocus.scheduleReturn(panel) { [weak self] in
            let review = self?.islandView?.speakerReviewView as? NotchIslandSpeakerReviewView
            return review?.hasFocusedNameField != true
        }
    }

    // MARK: - Rendering

    func render(animated: Bool = true, refreshCallPrompt: Bool = false) {
        if NotchIslandPresentation.stickyKey(dictation: dictation, meeting: meeting, callPrompt: callPrompt, speakerReview: speakerReview) == nil {
            collapsedStickyKey = nil
        }
        let layout = NotchIslandPresentation.layout(
            dictation: dictation,
            meeting: meeting,
            callPrompt: callPrompt,
            recentInsert: recentInsert,
            expanded: expanded,
            collapsedStickyKey: collapsedStickyKey,
            speakerReview: speakerReview
        )
        lastLayout = layout
        reportSpeakerReviewVisibility(layout.showsSpeakerReview)
        reportCallPromptVisibility()
        let review = islandView?.speakerReviewView as? NotchIslandSpeakerReviewView
        panel?.acceptsKeyForTyping = NotchIslandPresentation.speakerReviewKeepsKeyboard(
            speakerReview, onScreen: layout.showsSpeakerReview, hasOpenNameField: review?.hasOpenNameField == true
        )
        if !layout.showsSpeakerReview || speakerReview?.stage != .naming {
            keyboardFocus.returnKeyboardIfHeld(panel)
        } else if panel?.acceptsKeyForTyping == false {
            scheduleKeyboardReturn()
        }
        guard !layout.isEmpty else {
            hide(animated: animated)
            return
        }

        let (panel, islandView) = ensurePanel()
        // Hidden from screen sharing and screenshots unless the person
        // turned it on in Settings; read each time so the switch applies at once.
        panel.applyScreenSharingPreference()
        let screen = currentScreen()
        live.dictationElapsed = listeningSince.map { Date().timeIntervalSince($0) } ?? 0
        islandView.apply(layout, live: live, refreshCallPrompt: refreshCallPrompt)
        var edgeProgress: Double?
        if layout.showsEdgeProgress, case .transcribing(let progress?, _)? = meeting?.phase {
            edgeProgress = progress
        }
        islandView.setGeometry(screen: screen, hasDrop: layout.drop != nil, edgeProgress: edgeProgress)

        let widths = islandView.wingContentWidths
        lastWingWidths = widths
        let size = NotchIslandGeometry.islandSize(
            screen: screen,
            leftContent: widths.left,
            rightContent: widths.right,
            dropHeight: islandView.measureDropHeight(screen: screen)
        )
        let frame = NotchIslandGeometry.frame(screen: screen, size: size)

        let radius = islandView.currentCornerRadius
        if !isShown {
            islandView.resetBlur()
            isShown = true
            hideGeneration += 1
            hideFallbackTask?.cancel()
            hideFallbackTask = nil
            let appearingFromHidden = !panel.isVisible
            let start = appearingFromHidden ? NotchIslandGeometry.collapsedFrame(screen: screen) : presentedShapeFrame(panel, islandView)
            let startRadius = appearingFromHidden ? NotchIslandGeometry.collapsedRadius(screen: screen) : islandView.presentedCornerRadius
            targetFrame = frame
            islandView.setContentVisible(false, animated: false)
            springShape(panel, islandView, from: start, fromRadius: startRadius, to: frame, radius: radius, spring: animated ? growSpring(screen) : nil)
            panel.orderFrontRegardless()
            startPointerWatch()
            islandView.setContentVisible(true, animated: animated)
            if animated {
                islandView.blurContent(in: true)
            }
            updateTicker()
            return
        }
        guard targetFrame != frame || islandView.shapeCornerRadius != radius else {
            pointerMoved(syncCountdowns: true)
            return
        }
        targetFrame = frame
        springShape(
            panel,
            islandView,
            from: presentedShapeFrame(panel, islandView),
            fromRadius: islandView.presentedCornerRadius,
            to: frame,
            radius: radius,
            spring: animated ? NotchIslandMotion.resize : nil
        )
        pointerMoved(syncCountdowns: true)
    }

    private func growSpring(_ screen: NotchIslandScreenInfo) -> NotchIslandMotion.Spring {
        screen.hasNotch ? NotchIslandMotion.grow : NotchIslandMotion.growFromEdge
    }

    /// The shape's current on-screen rect, mid-spring included.
    private func presentedShapeFrame(_ panel: NSPanel, _ islandView: NotchIslandView) -> NSRect {
        let shape = islandView.presentedShapeRect
        let canvas = panel.frame
        return NSRect(x: canvas.minX + shape.minX, y: canvas.maxY - shape.maxY, width: shape.width, height: shape.height)
    }

    /// Springs the shape from one on-screen rect to another. The window
    /// stays put while the island is up (a fixed envelope with room for the
    /// overshoot); only Core Animation moves the shape, so the window can
    /// never resize out of step with it.
    private func springShape(
        _ panel: NotchIslandPanel,
        _ islandView: NotchIslandView,
        from start: NSRect,
        fromRadius: CGFloat,
        to end: NSRect,
        radius: CGFloat,
        spring: NotchIslandMotion.Spring?,
        completion: (() -> Void)? = nil
    ) {
        let screen = currentScreen()
        let needed = NotchIslandGeometry.envelope(screen: screen, containing: [start, end], margin: NotchIslandMotion.springMargin)
        let oldCanvas = panel.frame
        let canvas: NSRect
        if !panel.isVisible {
            canvas = needed
        } else if oldCanvas.contains(needed) {
            canvas = oldCanvas
        } else {
            canvas = oldCanvas.union(needed)
        }
        func local(_ rect: NSRect) -> CGRect {
            CGRect(x: rect.minX - canvas.minX, y: canvas.maxY - rect.maxY, width: rect.width, height: rect.height)
        }
        // Where the wings' content sits now, to slide it from there. Not on
        // the first grow, where the content starts in place.
        let slidesContent = spring != nil && completion == nil && panel.isVisible
        let previousAnchors = islandView.contentAnchors().map { $0 + oldCanvas.minX - canvas.minX }
        if canvas != oldCanvas || !panel.isVisible {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            panel.setFrame(canvas, display: false)
            islandView.frame = NSRect(origin: .zero, size: canvas.size)
            CATransaction.commit()
        }
        islandView.setIslandRect(local(end))
        if slidesContent, let spring {
            islandView.slideContent(from: previousAnchors, spring: spring)
        }
        islandView.morph(from: local(start), fromRadius: fromRadius, to: local(end), radius: radius, spring: spring) {
            completion?()
        }
    }

    // MARK: - Pointer

    private func startPointerWatch() {
        guard pointerMonitors.isEmpty else {
            pointerMoved(syncCountdowns: true)
            return
        }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in
            // Global monitors deliver on the main thread, like the local one.
            MainActor.assumeIsolated { self?.pointerMoved() }
        }) {
            pointerMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.pointerMoved() }
            return event
        }) {
            pointerMonitors.append(local)
        }
        pointerMoved(syncCountdowns: true)
    }

    private func stopPointerWatch() {
        pointerMonitors.forEach { NSEvent.removeMonitor($0) }
        pointerMonitors = []
        panel?.ignoresMouseEvents = true
    }

    /// Clicks go to whatever is under the envelope unless the pointer is on
    /// the island itself.
    private func pointerMoved(syncCountdowns: Bool = false) {
        guard isShown, let panel else { return }
        let inside = isPointerOverIsland
        if panel.ignoresMouseEvents == inside {
            panel.ignoresMouseEvents = !inside
        }
        handleHover(inside, syncCountdowns: syncCountdowns)
    }

    /// Timers and countdowns tick without rebuilding the island, unless a
    /// digit is added (9:59 → 10:00) and a wing needs more room.
    private func refreshLive() {
        guard isShown, let islandView else { return }
        live.dictationElapsed = listeningSince.map { Date().timeIntervalSince($0) } ?? 0
        islandView.updateLive(live)
        let widths = islandView.wingContentWidths
        if widths.left != lastWingWidths.left || widths.right != lastWingWidths.right {
            render()
        }
    }

    private func hide(animated: Bool) {
        hoverTask?.cancel()
        hoverTask = nil
        tickTask?.cancel()
        tickTask = nil
        dictationBarsClock.stop()
        islandView?.releaseKeptDictationDrop()
        expanded = false
        isHovered = false
        guard isShown, let panel, let islandView else { return }
        isShown = false
        targetFrame = nil
        stopPointerWatch()
        hideGeneration += 1
        let generation = hideGeneration
        let finish = { [weak self] in
            guard let self, self.hideGeneration == generation, !self.isShown else { return }
            self.hideFallbackTask?.cancel()
            self.hideFallbackTask = nil
            self.panel?.orderOut(nil)
            // The hide left the content blurred; nothing shows it now, and the
            // next show resets it anyway, so let the filter go while hidden.
            self.islandView?.resetBlur()
            self.screen = nil
        }
        guard animated, !NotchIslandPalette.reduceMotion, let screen else {
            finish()
            return
        }
        // Content fades and softens while the shape pulls back into the
        // notch (or up into the top edge).
        islandView.setContentVisible(false, animated: true)
        islandView.blurContent(in: false)
        springShape(
            panel,
            islandView,
            from: presentedShapeFrame(panel, islandView),
            fromRadius: islandView.presentedCornerRadius,
            to: NotchIslandGeometry.collapsedFrame(screen: screen),
            radius: NotchIslandGeometry.collapsedRadius(screen: screen),
            spring: NotchIslandMotion.shrink,
            completion: finish
        )
        // Core Animation's "done" can be lost (the Mac sleeping mid-shrink);
        // take the window down anyway once the shrink must be over.
        hideFallbackTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: NotchIslandMotion.hideFallbackNanoseconds)
            guard !Task.isCancelled else { return }
            finish()
        }
    }

    func ensurePanel() -> (NotchIslandPanel, NotchIslandView) {
        if let panel, let islandView { return (panel, islandView) }
        let initial = NSRect(x: 0, y: 0, width: NotchIslandGeometry.minimumTabWidth, height: NotchIslandGeometry.tabRowHeight)
        let panel = NotchIslandPanel(contentRect: initial, styleMask: [], backing: .buffered, defer: true)
        let view = NotchIslandView(frame: initial)
        view.autoresizingMask = [.width, .height]
        view.onAction = { [weak self] action in self?.handleAction(action) }
        view.onBackgroundClick = { [weak self] in self?.handleBackgroundClick() }
        view.menuProvider = { [weak self] in self?.meetingMenuProvider?() }
        view.targetAppIconProvider = { [weak self] in self?.targetAppIcon() }
        panel.contentView = view
        screenSharingObserver = panel.observeScreenSharingPreference()
        self.panel = panel
        self.islandView = view
        return (panel, view)
    }

    /// The display the island is on, chosen once per show and kept while it
    /// is up (see `NotchIslandScreenChoice`).
    private func currentScreen() -> NotchIslandScreenInfo {
        if let screen { return screen }
        let screens = NSScreen.screens
        let focusedField = NotchIslandScreenChoice.looksUpFocusedField(
            dictationOpensIsland: dictation != nil,
            screenCount: screens.count
        ) ? focusedFieldRect() : nil
        let chosenFrame = NotchIslandScreenChoice.screenFrame(
            focusedFieldRect: focusedField,
            mouseLocation: NSEvent.mouseLocation,
            screenFrames: screens.map(\.frame),
            mainScreenFrame: NSScreen.main?.frame
        )
        let resolved: NotchIslandScreenInfo
        if let nsScreen = chosenFrame.flatMap({ frame in screens.first { $0.frame == frame } })
            ?? NSScreen.main
            ?? screens.first {
            resolved = NotchIslandGeometry.screenInfo(
                frame: nsScreen.frame,
                safeAreaTop: nsScreen.safeAreaInsets.top,
                leftAuxiliaryWidth: nsScreen.auxiliaryTopLeftArea?.width,
                rightAuxiliaryWidth: nsScreen.auxiliaryTopRightArea?.width,
                visibleBottom: nsScreen.visibleFrame.minY
            )
        } else {
            resolved = NotchIslandScreenInfo(
                frame: NSRect(x: 0, y: 0, width: 1440, height: 900),
                notchWidth: nil,
                rowHeight: NotchIslandGeometry.tabRowHeight
            )
        }
        screen = resolved
        return resolved
    }

    /// Where the focused text field of the app the words go to sits, in
    /// global Cocoa coordinates. One Accessibility round trip, bounded by
    /// `AccessibilityBridge`'s timeout; `currentScreen()` asks once per show.
    /// A "Not pasted" notice with no dictation app pastes into whatever is in
    /// front, so that app's field counts then.
    private func focusedFieldRect() -> CGRect? {
        guard let app = targetApp ?? NotchIslandKeyboardFocus.frontmostOtherApp(),
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let axRect = AccessibilityBridge.focusedTextFieldRect(for: app),
              let primaryFrame = NSScreen.screens.first?.frame else { return nil }
        return DictationOverlayPlacementPolicy.cocoaRect(fromAccessibilityRect: axRect, primaryScreenFrame: primaryFrame)
    }

    private func updateTicker() {
        updateDictationBarsClock()
        guard isShown, dictation?.phase == .listening else {
            tickTask?.cancel()
            tickTask = nil
            return
        }
        guard tickTask == nil else { return }
        tickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled else { return }
                self?.refreshLive()
            }
        }
    }

    // MARK: - The dictation that just landed

    private func scheduleRecentInsertExpiry() {
        recentInsertTask?.cancel()
        recentInsertTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.recentInsertLinger)
            // Reading it or reaching for Copy keeps it up.
            while let self, !Task.isCancelled, self.isHovered || self.expanded {
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            guard !Task.isCancelled, let self else { return }
            self.recentInsertTask = nil
            self.recentInsert = nil
            self.render()
        }
    }

    private func clearRecentInsert() {
        recentInsertTask?.cancel()
        recentInsertTask = nil
        recentInsert = nil
    }

    // MARK: - Pointer and taps

    private func handleHover(_ hovered: Bool, syncCountdowns: Bool) {
        let changed = hovered != isHovered
        // A new drop's ring and clock need the current hover even with no pointer motion.
        guard changed || syncCountdowns else { return }
        isHovered = hovered
        islandView?.setCountdownPaused(hovered)
        if callPrompt != nil { callHoverHandler?(hovered) }
        if speakerReview != nil { speakerReviewHoverHandler?(hovered) }
        guard changed, isShown, isHovered == hovered else { return }
        hoverTask?.cancel()
        hoverTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: hovered ? Self.hoverOpenDelay : Self.hoverCloseDelay)
            guard !Task.isCancelled else { return }
            if !hovered {
                // An exit can arrive while the shape resizes under a still
                // pointer; only close once the pointer has really left.
                while self?.isPointerOverIsland == true {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard !Task.isCancelled else { return }
                }
            }
            guard let self, self.isHovered == hovered, self.expanded != hovered else { return }
            self.expanded = hovered
            self.render()
        }
    }

    private func handleBackgroundClick() {
        if case .message? = dictation?.phase {
            dictationActionHandler?(.dictationDismissMessage)
            return
        }
        // Clicks between the review's rows mean nothing; Later and Done
        // are the ways out.
        if case .speakerReview? = lastLayout?.drop { return }
        let stickyKey = NotchIslandPresentation.stickyKey(dictation: dictation, meeting: meeting, callPrompt: callPrompt, speakerReview: speakerReview)
        if let stickyKey, lastLayout?.dropIsSticky == true {
            // Close the drop-down that opened by itself. It stays closed
            // until something new needs saying; a hover or click reopens it.
            collapsedStickyKey = stickyKey
            expanded = false
        } else {
            expanded.toggle()
        }
        hoverTask?.cancel()
        render()
    }

    private func handleAction(_ action: NotchIslandAction) {
        switch action.owner {
        case .dictation:
            dictationActionHandler?(action)
        case .meeting:
            meetingActionHandler?(action)
        case .callPrompt:
            callActionHandler?(action)
        case .island:
            handleOwnAction(action)
        }
    }

    private func handleOwnAction(_ action: NotchIslandAction) {
        switch action {
        case .meetingCopyTranscript:
            copyLiveTranscript()
        case .copyLastDictation:
            guard let text = recentInsert?.text, !text.isEmpty else { return }
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            recentInsert?.title = "Copied"
            expanded = false
            render()
            scheduleRecentInsertExpiry()
        case .pasteLastDictation:
            RecentDictationPasteAction.request(
                visibleText: { self.recentInsert?.text },
                dismiss: {
                    self.clearRecentInsert()
                    self.expanded = false
                    self.render()
                },
                deliver: { self.onPasteLastDictation?($0) }
            )
        default:
            break
        }
    }
}
