// SpeakerPeoplePersonRow.swift
// One saved person in Settings › Speakers' quiet list: their name, and one
// quiet line under it ("12 meetings", "12 meetings · same as Mark?",
// "3 meetings · still learning"; words in SpeakerPeopleQuietList). Play
// sample, the ••• menu (rename, merge, undo merge, delete) and Name for an
// unnamed voice show on hover or keyboard focus in the row, and each is also a
// named VoiceOver action on the row. A click opens the rename field in place; the
// "same as" words open the merge confirm. The list is
// SpeakerPeoplePrintSections.swift.

import SwiftUI
import AppKit
import TranscriptedCore

struct SpeakerPersonRow: View {
    let profile: SpeakerProfile
    @ObservedObject var model: SpeakerPeopleSettingsViewModel
    /// Observed directly so play/stop/finish reliably re-renders THIS row.
    @ObservedObject private var playback = SpeakerClipPlayback.shared
    /// Lifted to the parent list so opening one person closes any other —
    /// "one person open at a time", per spec.
    @Binding var expandedPersonID: UUID?

    @State private var nameDraft: String?
    @State private var renameErrorMessage: String?
    @State private var isSavingRename = false
    @State private var showDeleteConfirmation = false
    @State private var actionErrorMessage: String?
    @State private var pendingMergeTarget: SpeakerProfile?
    @State private var showMergeConfirmation = false
    @State private var showUnmergeConfirmation = false

    @State private var isHovering = false
    /// Keyboard focus anywhere in the row shows its actions, like hover.
    @FocusState private var focusedControl: RowControl?
    @State private var isMenuFocused = false
    /// Bumped by VoiceOver's "Merge into…" to pop the ••• menu.
    @State private var menuRequest = 0

    private enum RowControl: Hashable { case name, sameAs, play, nameButton }

    private var isExpandedRow: Bool { expandedPersonID == profile.id }
    private var typedName: String { nameDraft ?? profile.displayName ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Button(action: toggleExpansion) {
                        Text(displayName)
                            .font(TextRole.body.font(weight: .semibold))
                            .foregroundStyle(profile.displayName == nil ? LibraryTokens.ink2 : Color.primary)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .focused($focusedControl, equals: .name)
                    .accessibilityHint(isExpandedRow ? "Close name editor" : "Open name editor")

                    // "12 meetings", with at most one quiet extra: "same as
                    // Mark?" (the merge suggestion; clicking it asks to
                    // merge) or "still learning".
                    if let duplicate = likelyDuplicate {
                        HStack(spacing: 0) {
                            Text(SpeakerPeopleQuietList.meetingsText(profile.callCount) + " \u{00B7} ")
                                .font(LibraryTokens.meta)
                                .monospacedDigit()
                                .foregroundStyle(LibraryTokens.ink2)
                            Button {
                                pendingMergeTarget = duplicate
                                showMergeConfirmation = true
                            } label: {
                                Text(SpeakerPeopleQuietList.sameAsPhrase(for: duplicate.displayName))
                                    .font(LibraryTokens.meta)
                                    .foregroundStyle(LibraryTokens.ink2)
                                    .underline(pattern: .dot)
                                    // A 24 pt tall target that doesn't make the line taller.
                                    .frame(minHeight: 24)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .focused($focusedControl, equals: .sameAs)
                            .padding(.vertical, -4)
                            .help("Merge into \(SpeakerDuplicateCandidate.displayName(for: duplicate))")
                            .accessibilityIdentifier("transcripted.speakers.person.same-as")
                        }
                        .lineLimit(1)
                    } else {
                        Text(metadataLine)
                            .font(LibraryTokens.meta)
                            .monospacedDigit()
                            .foregroundStyle(LibraryTokens.ink2)
                            .lineLimit(1)
                    }

                    if isPlaying, let quote = displayedQuote {
                        Text("“\(quote)”")
                            .font(LibraryTokens.meta)
                            .foregroundStyle(LibraryTokens.ink2)
                            .lineLimit(2)
                    }
                }
                .help(rowHelp)

                Spacer(minLength: 12)

                // Actions show on hover, on keyboard focus anywhere in the
                // row, while the row is open, or while its sample plays.
                // Hidden, they take no clicks; VoiceOver reaches every one
                // through the row's named actions below.
                HStack(spacing: 4) {
                    if hasClip { playButton }
                    // An unnamed voice says what to do with it.
                    if profile.displayName == nil, !isExpandedRow {
                        Button("Name") { toggleExpansion() }
                            .buttonStyle(.transcriptedQuiet)
                            .controlSize(.small)
                            .focused($focusedControl, equals: .nameButton)
                            .accessibilityIdentifier("transcripted.speakers.person.name")
                    }
                    rowMenu
                }
                .opacity(showsActions ? 1 : 0)
                .allowsHitTesting(showsActions)
                .animation(.easeOut(duration: 0.12), value: showsActions)
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 12)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: LibraryTokens.radiusRaised, style: .continuous)
                    .fill((isHovering || isExpandedRow) ? LibraryTokens.rowHover : Color.clear)
            )
            .padding(.horizontal, -12)
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.12)) { isHovering = hovering }
            }
            // Clicking a print with a clip plays it without opening or
            // closing the card (its own tap gesture above wins); ••• opens
            // its menu. Anywhere else on the row toggles the card.
            .onTapGesture { toggleExpansion() }
            .accessibilityElement(children: .contain)
            // "Check name" and "Waiting in review" aren't drawn; VoiceOver
            // still says them, on the row itself (the name button keeps its
            // own "Open name editor" hint).
            .accessibilityHint(
                SpeakerPeopleQuietList.rowAccessibilityHint(statusNote: statusNote, standingExplanation: standingExplanation) ?? ""
            )
            .accessibilityActions {
                ForEach(accessibilityRowActions, id: \.title) { action in
                    Button(action.title) { perform(action) }
                }
            }
            .accessibilityIdentifier("transcripted.speakers.person.row")

            if let actionErrorMessage {
                Text(actionErrorMessage)
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.attention)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if isExpandedRow {
                expansionCard
            }
        }
        .onChange(of: isExpandedRow) { _, expanded in
            if !expanded, !isSavingRename {
                nameDraft = nil
                renameErrorMessage = nil
            }
        }
        .alert(deleteConfirmationTitle, isPresented: $showDeleteConfirmation) {
            Button("Delete", role: .destructive) {
                actionErrorMessage = nil
                model.delete(profile: profile) { didDelete in
                    if didDelete { SpeakerLibraryEditTelemetry.track(.deletePerson, surface: .speakersPage, wasAutoLabeled: nil) }
                    actionErrorMessage = SpeakerVoiceRowMenuPolicy.deleteErrorMessage(didDelete: didDelete)
                }
            }
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: {
            Text(deleteConfirmationMessage)
        }
        .alert(
            mergeConfirmationTitle,
            isPresented: $showMergeConfirmation,
            presenting: pendingMergeTarget
        ) { target in
            Button("Merge") {
                actionErrorMessage = nil
                model.merge(source: profile, into: target) { didMerge in
                    if didMerge { SpeakerLibraryEditTelemetry.track(.mergePeople, surface: .speakersPage, wasAutoLabeled: nil) }
                    actionErrorMessage = didMerge ? nil : "Couldn't merge them. Try again."
                }
                // Only collapse an expansion that belongs to the merge —
                // an unrelated open speaker (and its rename draft) stays put.
                if expandedPersonID == profile.id || expandedPersonID == target.id {
                    expandedPersonID = nil
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Combines their voices and renames past transcripts. You can undo it from •••; past transcripts keep the merged name.")
        }
        .alert(unmergeConfirmationTitle, isPresented: $showUnmergeConfirmation) {
            Button("Undo merge") {
                actionErrorMessage = nil
                model.unmerge(into: profile) { didUnmerge in
                    if didUnmerge { SpeakerLibraryEditTelemetry.track(.unmergePeople, surface: .speakersPage, wasAutoLabeled: nil) }
                    actionErrorMessage = didUnmerge ? nil : "Couldn't undo the merge. Try again."
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Splits them again for future meetings. Past transcripts keep the merged name.")
        }
    }

    private func toggleExpansion() {
        guard !isSavingRename else { return }
        expandedPersonID = isExpandedRow ? nil : profile.id
    }

    private func cancelRename() {
        guard !isSavingRename, isExpandedRow else { return }
        nameDraft = nil
        renameErrorMessage = nil
        expandedPersonID = nil
    }

    private var rowMenu: some View {
        SpeakerCompactIconLabel(
            systemName: "ellipsis",
            foregroundColor: .secondary,
            fontSize: 13,
            fontWeight: .semibold,
            normalFill: .clear,
            normalStroke: .clear
        )
        .accessibilityHidden(true)
        .overlay {
            SpeakerRowMoreMenuButton(
                accessibilityLabel: profile.displayName == nil ? "Voice actions" : "Person actions",
                accessibilityIdentifier: "transcripted.speakers.person.menu",
                toolTip: "Rename, merge or delete",
                menuRequest: menuRequest,
                onFocusChange: { isMenuFocused = $0 },
                buildMenu: {
                    let menu = NSMenu()
                    menu.autoenablesItems = false

                    if hasClip {
                        menu.addItem(SpeakerRowClosureMenuItem(
                            title: isPlaying ? "Stop sample" : "Play sample",
                            action: { model.playSample(for: profile.id) }
                        ))
                    }

                    menu.addItem(SpeakerRowClosureMenuItem(
                        title: profile.displayName == nil ? "Name…" : "Rename…",
                        action: { expandedPersonID = profile.id }
                    ))

                    let mergeTargets = model.mergeTargets(for: profile)
                    if !mergeTargets.isEmpty {
                        let mergeItem = NSMenuItem(title: "Merge into", action: nil, keyEquivalent: "")
                        let submenu = NSMenu(title: "Merge into")
                        submenu.autoenablesItems = false
                        for target in mergeTargets {
                            submenu.addItem(SpeakerRowClosureMenuItem(
                                title: mergeLabel(for: target),
                                action: {
                                    pendingMergeTarget = target
                                    showMergeConfirmation = true
                                }
                            ))
                        }
                        mergeItem.submenu = submenu
                        menu.addItem(mergeItem)
                    }

                    if model.undoableMerge(for: profile) != nil {
                        menu.addItem(SpeakerRowClosureMenuItem(
                            title: "Undo merge…",
                            action: { showUnmergeConfirmation = true }
                        ))
                    }

                    menu.addItem(.separator())

                    menu.addItem(SpeakerRowClosureMenuItem(
                        title: "Delete…",
                        action: { showDeleteConfirmation = true }
                    ))
                    return menu
                }
            )
        }
        .fixedSize()
        // Consume taps on the AppKit button so clicks never fall through to
        // the row's `.onTapGesture { toggleExpansion() }` behind the menu.
        .gesture(TapGesture().onEnded {})
    }

    private var displayName: String {
        profile.displayName ?? "Unknown voice"
    }

    private var mergeConfirmationTitle: String {
        let source = SpeakerDuplicateCandidate.displayName(for: profile)
        guard let pendingMergeTarget else {
            return "Merge “\(source)” into someone else?"
        }
        return "Merge “\(source)” into “\(SpeakerDuplicateCandidate.displayName(for: pendingMergeTarget))”?"
    }

    private var unmergeConfirmationTitle: String {
        let name = SpeakerDuplicateCandidate.displayName(for: profile)
        if let merge = model.undoableMerge(for: profile), let sourceName = merge.sourceName {
            return "Undo merge of “\(sourceName)” into “\(name)”?"
        }
        return "Undo the last merge into “\(name)”?"
    }

    private var metadataLine: String {
        SpeakerPeopleQuietList.subtitle(
            meetings: profile.callCount,
            hasLikelyDuplicate: false,
            sameAsName: nil,
            isStillLearning: isStillLearning
        )
    }

    // MARK: - Expansion

    /// The opened row, in place: just the rename field (the row above is
    /// still the identity, the print still plays, ••• still merges and
    /// deletes), plus, for an unnamed voice with a queued meeting, saved
    /// people still learning as one-click names.
    private var expansionCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                expansionNameField
                Button("Save", action: commitRename)
                    .buttonStyle(.transcriptedPrimary)
                    .disabled(!SpeakerEveryoneRenamePolicy.acceptsSubmit(typed: typedName, saveInFlight: isSavingRename))
                    .padding(.top, 2)
                Button("Cancel", action: cancelRename)
                    .buttonStyle(.transcriptedQuiet)
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSavingRename)
                    .padding(.top, 2)
            }
            .controlSize(.small)
            if !joinChips.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Or one of these. It counts as a yes for them.")
                        .font(TextRole.small.font())
                        .foregroundStyle(LibraryTokens.ink3)
                    HStack(spacing: 6) {
                        ForEach(joinChips) { chip in
                            SpeakerNameChipButton(chip: chip, isDisabled: isSavingRename) {
                                if let person = chip.person { join(person) }
                            }
                        }
                    }
                }
                .accessibilityIdentifier("transcripted.speakers.person.expansion.join")
            }
            if let renameErrorMessage {
                Text(renameErrorMessage).font(LibraryTokens.meta).foregroundStyle(LibraryTokens.attention)
            }
        }
        .padding(.leading, 0)
        .padding(.vertical, 4)
        .padding(.bottom, 8)
        .accessibilityIdentifier("transcripted.speakers.person.expansion")
    }

    private var expansionNameField: some View {
        SpeakerNameAutocompleteField(
            text: Binding(get: { typedName }, set: { draft in
                nameDraft = draft
                renameErrorMessage = nil
            }),
            placeholder: "Who\u{2019}s this?",
            options: nameSuggestions,
            accessibilityIdentifier: "transcripted.speakers.person.expansion.name",
            autoFocus: true,
            onSubmit: commitRename,
            onCancel: cancelRename
        )
        .frame(minWidth: 180, maxWidth: 280)
    }

    private var nameSuggestions: [SpeakerNameChoice] {
        SpeakerNameSuggestionSource.options(from: model.profiles, excluding: profile.id)
    }

    /// For an unnamed voice that still has a queued meeting: saved people
    /// still learning, offered the way its review card offers them.
    private var joinChips: [SpeakerNameChip] {
        guard profile.displayName == nil, model.canJoinSavedPerson(profile) else { return [] }
        return model.savedPeopleStillLearning(excluding: [], limit: 3)
            .filter { $0.id != profile.id }
            .compactMap { person in
                person.displayName.map {
                    SpeakerNameChip(name: $0, person: person, standing: model.namingStanding(for: person), isInvitee: false)
                }
            }
    }

    private func join(_ person: SpeakerProfile) {
        guard !isSavingRename else { return }
        isSavingRename = true
        renameErrorMessage = nil
        model.joinSavedPerson(profile, into: person) { didSave in
            isSavingRename = false
            if didSave {
                nameDraft = nil
                if isExpandedRow { expandedPersonID = nil }
            } else {
                renameErrorMessage = "Couldn't save — the meeting file may have moved."
            }
        }
    }

    private func commitRename() {
        guard SpeakerEveryoneRenamePolicy.acceptsSubmit(typed: typedName, saveInFlight: isSavingRename) else { return }
        let submittedDraft = typedName
        let trimmed = submittedDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        isSavingRename = true
        renameErrorMessage = nil
        // Naming a voice that had no name yet is a late review answer, not a rename.
        let hadName = !(profile.displayName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        model.renameFromEveryone(profile, to: trimmed) { [id = profile.id] didSave in
            if didSave, hadName { SpeakerLibraryEditTelemetry.track(.renamePerson, surface: .speakersPage, wasAutoLabeled: nil) }
            isSavingRename = false
            let box = SpeakerEveryoneRenamePolicy.nameBox(afterSave: didSave, typed: typedName, submitted: submittedDraft)
            renameErrorMessage = box.errorMessage
            if !box.isOpen {
                nameDraft = nil
                if expandedPersonID == id { expandedPersonID = nil }
            }
        }
    }

    /// Someone this voice is probably the same as: the first merge target,
    /// since duplicates sort first there.
    private var likelyDuplicate: SpeakerProfile? {
        guard model.duplicateCount(for: profile) > 0 else { return nil }
        return model.mergeTargets(for: profile).first
    }

    private var deleteConfirmationTitle: String {
        guard let name = profile.displayName, !name.isEmpty else { return "Delete this voice?" }
        return "Delete \(name)?"
    }

    /// An unnamed voice never had a name for transcripts to keep.
    private var deleteConfirmationMessage: String {
        guard let name = profile.displayName, !name.isEmpty else {
            return "Removes this voice and its sample. Transcripts keep their speaker labels."
        }
        return "Removes their voice and its sample. Transcripts keep the name."
    }

    /// Not drawn as a badge any more; it rides in the row's hover text so
    /// "Check name" and "Waiting in review" are still said, quietly.
    private var statusNote: String? {
        if profile.disputeCount > 0 {
            return "Check name"
        }
        if model.reviewStack.isWaitingForReview(profile) {
            return SpeakerReviewStack.waitingBadgeTitle
        }
        return nil
    }

    private var hasClip: Bool {
        model.clipURL(for: profile.id) != nil
    }

    private var isPlaying: Bool {
        model.clipURL(for: profile.id).map(playback.isPlaying) ?? false
    }

    /// While this row's clip plays, show the quote that was checked against
    /// the same bytes that started, not a later live reread.
    private var displayedQuote: String? {
        if let url = model.clipURL(for: profile.id), playback.isPlaying(url) {
            return playback.activeValidatedQuote
        }
        return nil
    }

    // MARK: - Quiet line and actions

    /// Nil for a voice with no name yet.
    private var standing: SpeakerNamingStanding? {
        model.namingStanding(for: profile)
    }

    private var isStillLearning: Bool {
        SpeakerPrintDirectory.row(standing: standing).section == .stillLearning
    }

    /// Actions show on hover, keyboard focus in the row, while the row is
    /// open, or while its sample plays.
    private var showsActions: Bool {
        SpeakerPeopleQuietList.showsRowActions(
            isHovering: isHovering,
            hasKeyboardFocus: focusedControl != nil || isMenuFocused,
            isExpanded: isExpandedRow,
            isPlaying: isPlaying
        )
    }

    /// Every hover-only button and ••• item as a named VoiceOver action.
    private var accessibilityRowActions: [SpeakerPeopleQuietList.RowAction] {
        SpeakerPeopleQuietList.rowActions(
            hasClip: hasClip,
            isPlaying: isPlaying,
            isNamed: profile.displayName != nil,
            hasMergeTargets: !model.mergeTargets(for: profile).isEmpty,
            canUndoMerge: model.undoableMerge(for: profile) != nil
        )
    }

    private func perform(_ action: SpeakerPeopleQuietList.RowAction) {
        switch action {
        case .playSample, .stopSample: model.playSample(for: profile.id)
        case .name, .rename: expandedPersonID = profile.id
        // The ••• menu holds every merge target, built only when asked.
        case .merge: menuRequest += 1
        case .undoMerge: showUnmergeConfirmation = true
        case .delete: showDeleteConfirmation = true
        }
    }

    /// Hover text for the name block: how far they are from being named on
    /// their own, plus a quiet status note when there is one.
    private var rowHelp: String {
        var parts: [String] = []
        if let statusNote { parts.append(statusNote) }
        parts.append(standingExplanation ?? (profile.displayName == nil ? "Name this voice" : "Rename"))
        return parts.joined(separator: ". ")
    }

    private var playButton: some View {
        Button {
            model.playSample(for: profile.id)
        } label: {
            Image(systemName: isPlaying ? "stop.fill" : "play.fill")
                .font(DesignTokens.IconSize.glyph.font(weight: .semibold))
                .foregroundStyle(LibraryTokens.ink2)
                .frame(
                    width: SpeakerPeopleSettingsPolishContract.minimumHitTarget,
                    height: SpeakerPeopleSettingsPolishContract.minimumHitTarget
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focusedControl, equals: .play)
        .help(SpeakerClipPlaybackPresentation.helpText(hasClip: hasClip, isPlaying: isPlaying))
        .accessibilityLabel(isPlaying ? "Stop sample" : "Play sample")
        .accessibilityIdentifier("transcripted.speakers.person.play")
    }

    /// Hover and VoiceOver hint: how far this person is from being named on
    /// their own. Nil for an unnamed voice.
    private var standingExplanation: String? {
        guard let standing else { return nil }
        return SpeakerNamingTierPresentation.explanation(
            name: displayName,
            confirmed: standing.confirmedMeetings,
            required: standing.requiredMeetings,
            tier: standing.tier,
            isTrusted: standing.isTrusted
        )
    }

    private func mergeLabel(for target: SpeakerProfile) -> String {
        let name = target.displayName ?? "Unknown voice"
        let meetings = target.callCount == 1 ? "1 meeting" : "\(target.callCount) meetings"
        return "\(name) (\(meetings))"
    }
}

/// Lazy AppKit menu button for Speakers rows so `Merge into` targets are built
/// on click rather than eagerly allocating O(N²) SwiftUI `Menu` items during
/// list render.
private struct SpeakerRowMoreMenuButton: NSViewRepresentable {
    let accessibilityLabel: String
    let accessibilityIdentifier: String
    let toolTip: String
    /// A change pops the menu (VoiceOver's "Merge into…").
    var menuRequest = 0
    /// Keyboard focus landing on or leaving the button.
    var onFocusChange: @MainActor (Bool) -> Void = { _ in }
    let buildMenu: @MainActor () -> NSMenu

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator(buildMenu: buildMenu)
        coordinator.shownRequest = menuRequest
        return coordinator
    }

    func makeNSView(context: Context) -> SpeakerRowRetainingButton {
        let button = SpeakerRowRetainingButton()
        button.isBordered = false
        button.isTransparent = false
        button.title = ""
        button.image = nil
        button.target = context.coordinator
        button.retainedActionTarget = context.coordinator
        button.action = #selector(Coordinator.showMenu(_:))
        button.setButtonType(.momentaryChange)
        button.toolTip = toolTip
        button.setAccessibilityLabel(accessibilityLabel)
        button.identifier = NSUserInterfaceItemIdentifier(accessibilityIdentifier)
        button.setAccessibilityIdentifier(accessibilityIdentifier)
        button.onFocusChange = onFocusChange
        return button
    }

    func updateNSView(_ button: SpeakerRowRetainingButton, context: Context) {
        context.coordinator.buildMenu = buildMenu
        button.target = context.coordinator
        button.retainedActionTarget = context.coordinator
        button.toolTip = toolTip
        button.setAccessibilityLabel(accessibilityLabel)
        button.identifier = NSUserInterfaceItemIdentifier(accessibilityIdentifier)
        button.setAccessibilityIdentifier(accessibilityIdentifier)
        button.onFocusChange = onFocusChange
        if menuRequest != context.coordinator.shownRequest {
            context.coordinator.shownRequest = menuRequest
            // After this update pass, so the menu opens from a settled view.
            let coordinator = context.coordinator
            Task { @MainActor [weak button] in
                guard let button else { return }
                coordinator.showMenu(button)
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SpeakerRowRetainingButton, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    final class Coordinator: NSObject {
        var buildMenu: @MainActor () -> NSMenu
        var shownRequest = 0

        init(buildMenu: @escaping @MainActor () -> NSMenu) {
            self.buildMenu = buildMenu
        }

        @MainActor @objc func showMenu(_ sender: NSButton) {
            let menu = buildMenu()
            menu.popUp(
                positioning: nil,
                at: NSPoint(x: 0, y: sender.bounds.height + 2),
                in: sender
            )
        }
    }
}

private final class SpeakerRowRetainingButton: NSButton {
    /// NSControl.target is weak; keep the coordinator alive with the button
    /// so SwiftUI view recycling cannot leave clicks as silent no-ops.
    var retainedActionTarget: AnyObject?
    var onFocusChange: (@MainActor (Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { report(focused: true) }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { report(focused: false) }
        return resigned
    }

    /// Off the responder change, so SwiftUI state isn't set mid-update.
    private func report(focused: Bool) {
        let onFocusChange = onFocusChange
        Task { @MainActor in onFocusChange?(focused) }
    }
}

private final class SpeakerRowClosureMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(title: String, action: @escaping @MainActor () -> Void) {
        self.handler = action
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        self.target = self
        self.keyEquivalentModifierMask = []
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @MainActor @objc private func invoke() {
        // Defer past NSMenu.popUp's modal tracking loop so SwiftUI `.alert`
        // state mutations reliably present confirmation dialogs.
        let action = handler
        Task { @MainActor in
            action()
        }
    }
}
