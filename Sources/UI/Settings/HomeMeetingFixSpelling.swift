import SwiftUI

/// What the "Fix spelling…" popover is about: the selected word or words,
/// where they sit (nil for the plain-text transcript, which can't fix a single
/// spot), and the saved people's names to suggest.
struct HomeMeetingHeardWord: Identifiable, Equatable {
    let id = UUID()
    let heard: String
    var spot: MisheardWordSpot?
    var names: [String] = []
}

/// Small popover from a transcript line's right-click menu: what was heard, a
/// "Correct to…" field with close matches from Corrections and saved people as
/// suggestions, and "Add to Corrections" (ticked by default).
///
/// Ticked: the rule is saved, every spot in this meeting changes, and then the
/// popover offers the other meetings that still say it, the same "Also in N
/// past meetings" offer, confirm step, backup and Undo as the Corrections
/// editor. Unticked: only the selected spot changes, with Undo, and nothing
/// goes to Corrections. The words stay on this Mac. File work runs off the
/// main actor.
struct HomeMeetingFixSpellingPopover: View {
    let word: HomeMeetingHeardWord
    let transcriptURL: URL
    let onDone: () -> Void

    private enum Stage: Equatable {
        case editing
        case saved
        case confirmingPast(DictionaryPastMeetingScan)
        case undone
    }

    @State private var stage: Stage = .editing
    @State private var correct = ""
    @State private var addToCorrections = true
    @State private var corrections: [CustomDictionaryEntry] = []
    @State private var isWorking = false
    @State private var message: String?
    /// What the saved stage said, put back when the confirm step goes Back.
    @State private var savedNote: String?
    /// The saved rule, once Corrections has it, for the past-meetings offer.
    @State private var savedPlan: MisheardWordFix.Plan?
    /// Other meetings that still say the heard words, offered after a save.
    @State private var pastScan: DictionaryPastMeetingScan?
    /// The counted meetings' capture ids, checked again before fixing them.
    @State private var pastCaptureIDs: [String: String?] = [:]
    /// The open meeting's capture id once read (`.some(nil)`: it has none),
    /// so a one-spot fix never writes a different capture under its name.
    @State private var openCaptureID: String??
    /// What this popover changed, newest first, for Undo.
    @State private var receipts: [DictionaryPastMeetingFixReceipt] = []
    /// The past-meetings count, cancelled if the popover closes first, so a
    /// count that finishes late never fixes anything on its own.
    @State private var previewToken: ScanCancellationToken?
    @FocusState private var isFieldFocused: Bool

    private var trimmed: String { correct.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Only a row's words can be fixed in one spot; the plain-text transcript
    /// always saves a rule.
    private var savesRule: Bool { addToCorrections || word.spot == nil }

    private var suggestions: [String] {
        MisheardWordFix.suggestions(heard: word.heard, typed: correct, corrections: corrections, names: word.names)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("Heard").foregroundStyle(.secondary)
                Text("\u{201C}\(word.heard)\u{201D}").fontWeight(.medium).lineLimit(2)
            }
            if stage == .editing {
                editingFields
            }
            if let message {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                buttons
            }
        }
        .padding(14)
        .frame(width: 300)
        .onAppear {
            isFieldFocused = true
            corrections = CustomDictionaryPreferences.entries()
            let url = transcriptURL
            Task {
                let id = await Task.detached(priority: .userInitiated) { MisheardWordFix.captureID(of: url) }.value
                openCaptureID = .some(id)
            }
        }
        .onDisappear {
            previewToken?.cancel()
            previewToken = nil
        }
    }

    @ViewBuilder
    private var editingFields: some View {
        TextField("Correct to\u{2026}", text: $correct)
            .textFieldStyle(.roundedBorder)
            .focused($isFieldFocused)
            .onSubmit(save)
            .disabled(isWorking)
        let offered = suggestions
        if !offered.isEmpty {
            HStack(spacing: 6) {
                ForEach(offered, id: \.self) { suggestion in
                    Button {
                        correct = suggestion
                        message = nil
                    } label: {
                        Text(suggestion)
                            .font(LibraryTokens.meta)
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                RoundedRectangle(cornerRadius: LibraryTokens.radiusControl, style: .continuous)
                                    .fill(LibraryTokens.rowHover)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Use \u{201C}\(suggestion)\u{201D}")
                    .disabled(isWorking)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Suggestions")
        }
        if word.spot != nil {
            Toggle(isOn: $addToCorrections) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(MisheardWordFixCopy.addToCorrections)
                    Text(MisheardWordFixCopy.rule(heard: word.heard, correct: correct))
                        .font(LibraryTokens.small)
                        .foregroundStyle(LibraryTokens.ink3)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .toggleStyle(.checkbox)
            .disabled(isWorking)
            .onChange(of: addToCorrections) { _, _ in message = nil }
        } else {
            Text(MisheardWordFixCopy.rule(heard: word.heard, correct: correct))
                .font(LibraryTokens.small)
                .foregroundStyle(LibraryTokens.ink3)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        Text(savesRule ? MisheardWordFixCopy.everyOccurrence(word.heard) : MisheardWordFixCopy.onlyThisSpot)
            .font(LibraryTokens.small)
            .foregroundStyle(LibraryTokens.ink3)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var buttons: some View {
        switch stage {
        case .editing:
            Button(MisheardWordFixCopy.saveAction(addToCorrections: savesRule), action: save)
                .keyboardShortcut(.defaultAction)
                // Waits for the shown meeting's identity (one small read).
                .disabled(trimmed.isEmpty || trimmed == word.heard || isWorking || openCaptureID == nil)
        case .saved:
            if !receipts.isEmpty {
                Button(DictionaryPastMeetingFixCopy.undoAction, action: undo)
                    .disabled(isWorking)
            }
            if let pastScan {
                Button(DictionaryPastMeetingFixCopy.fixAction(pastScan.meetingCount)) {
                    savedNote = message
                    stage = .confirmingPast(pastScan)
                    message = savedPlan.map { DictionaryPastMeetingFixCopy.confirmMessage($0.rewrite, scan: pastScan) }
                }
                .disabled(isWorking)
            }
            Button("Done", action: onDone)
                .keyboardShortcut(.defaultAction)
        case .confirmingPast(let scan):
            Button("Back") {
                stage = .saved
                message = savedNote
            }
            .disabled(isWorking)
            Button(DictionaryPastMeetingFixCopy.confirmAction(scan)) { fixPast() }
                .keyboardShortcut(.defaultAction)
                .disabled(isWorking)
        case .undone:
            Button("Done", action: onDone)
                .keyboardShortcut(.defaultAction)
        }
    }

    // MARK: Actions

    private func save() {
        guard stage == .editing, !isWorking, openCaptureID != nil else { return }
        if savesRule {
            switch MisheardWordFix.plan(heard: word.heard, correct: trimmed) {
            case .failure(let refusal):
                message = MisheardWordFixCopy.refusal(refusal, heard: word.heard).map { text in
                    let canFixSpot = word.spot != nil && (refusal == .commonWords || refusal == .lowercaseOnly)
                    return canFixSpot ? text + MisheardWordFixCopy.untickHint : text
                }
            case .success(let plan):
                saveRule(plan)
            }
        } else if let spot = word.spot {
            switch MisheardWordFix.spotFix(heard: word.heard, correct: trimmed) {
            case .failure(let refusal):
                message = MisheardWordFixCopy.refusal(refusal, heard: word.heard)
            case .success(let fix):
                fixSpot(fix, at: spot)
            }
        }
    }

    private func saveRule(_ plan: MisheardWordFix.Plan) {
        isWorking = true
        message = nil
        let url = transcriptURL
        let expected = openCaptureID
        Task {
            let outcome = await Task.detached(priority: .userInitiated) {
                MisheardWordFix.save(
                    plan, fixingMeetingAt: url,
                    meetingsDirectory: MeetingStoragePaths.transcriptsFolder, backups: .default(),
                    expectedCaptureID: expected
                )
            }.value
            isWorking = false
            switch outcome {
            case .saved(let receipt, let openMeetingUpdated):
                if let receipt {
                    noteChanged(receipt)
                    receipts.insert(receipt, at: 0)
                }
                savedPlan = plan
                stage = .saved
                message = MisheardWordFixCopy.saved(receipt: receipt, openMeetingUpdated: openMeetingUpdated)
                countPastMeetings(plan, after: message ?? "")
            case .differentSpellingExists:
                message = MisheardWordFixCopy.differentSpelling
            case .full(let problem):
                message = problem
            case .notSaved:
                message = MisheardWordFixCopy.notSaved
            }
        }
    }

    /// After a save, counts the other meetings that still say the heard words
    /// and offers to fix them, like the line under a Corrections row.
    private func countPastMeetings(_ plan: MisheardWordFix.Plan, after note: String) {
        let token = ScanCancellationToken()
        previewToken = token
        let url = transcriptURL
        Task {
            let (scan, ids) = await Task.detached(priority: .utility) { () -> (DictionaryPastMeetingScan?, [String: String?]) in
                let scan = MisheardWordFix.preview(
                    plan, meetingsDirectory: MeetingStoragePaths.transcriptsFolder, excluding: url,
                    isCancelled: { token.isCancelled }
                )
                return (scan, MisheardWordFix.captureIDs(of: scan?.meetingURLs ?? []))
            }.value
            guard !token.isCancelled, stage == .saved else { return }
            previewToken = nil
            pastScan = scan
            pastCaptureIDs = ids
            if let scan {
                message = note + " " + DictionaryPastMeetingFixCopy.found(scan.meetingCount)
            }
        }
    }

    private func fixPast() {
        guard let plan = savedPlan, !isWorking else { return }
        isWorking = true
        Task {
            // Counted again now, and only the same captures, so a meeting
            // renamed or replaced while the confirm step was open is never
            // written under its old name.
            let counted = pastCaptureIDs
            let open = transcriptURL
            let receipt = await Task.detached(priority: .userInitiated) {
                let directory = MeetingStoragePaths.transcriptsFolder
                let urls = MisheardWordFix.preview(plan, meetingsDirectory: directory, excluding: open)?.meetingURLs ?? []
                return DictionaryPastMeetingFix.fix(
                    plan.rewrite, allEntries: CustomDictionaryPreferences.entries(),
                    meetingsAt: urls, backups: .default(),
                    isSameCapture: { url, raw in MisheardWordFix.isCountedCapture(url, raw: raw, counted: counted) }
                )
            }.value
            isWorking = false
            if receipt.fixedCount > 0 {
                noteChanged(receipt)
                receipts.insert(receipt, at: 0)
            }
            pastScan = nil
            stage = .saved
            message = DictionaryPastMeetingFixCopy.fixOutcomeNote(receipt)
                ?? DictionaryPastMeetingFixCopy.fixed(count: receipt.fixedCount, remaining: receipt.skippedCount)
        }
    }

    private func fixSpot(_ fix: CustomDictionaryEntry, at spot: MisheardWordSpot) {
        isWorking = true
        message = nil
        let url = transcriptURL
        let expected = openCaptureID
        Task {
            let outcome = await Task.detached(priority: .userInitiated) {
                MisheardWordFix.fixSpot(
                    fix, at: spot, inMeetingAt: url,
                    meetingsDirectory: MeetingStoragePaths.transcriptsFolder, backups: .default(),
                    expectedCaptureID: expected
                )
            }.value
            isWorking = false
            switch outcome {
            case .fixed(let receipt):
                noteChanged(receipt)
                receipts.insert(receipt, at: 0)
                stage = .saved
                message = MisheardWordFixCopy.fixedSpot
            case .notFound:
                message = MisheardWordFixCopy.spotNotFound
            case .busy:
                message = MisheardWordFixCopy.spotBusy
            }
        }
    }

    private func undo() {
        guard !isWorking, !receipts.isEmpty else { return }
        isWorking = true
        previewToken?.cancel()
        previewToken = nil
        let toUndo = receipts
        let ruleSaved = savedPlan != nil
        Task {
            let (result, remaining) = await Task.detached(priority: .userInitiated) {
                MisheardWordFix.undo(toUndo, meetingsDirectory: MeetingStoragePaths.transcriptsFolder, backups: .default())
            }.value
            isWorking = false
            if !result.restoredURLs.isEmpty {
                CaptureLibraryChangeBroadcaster.shared.noteArtifactsChanged(transcriptURLs: result.restoredURLs)
            }
            // Busy meetings keep their backups; Undo stays so it can try again.
            receipts = remaining
            pastScan = nil
            stage = remaining.isEmpty ? .undone : .saved
            message = MisheardWordFixCopy.undone(result, ruleSaved: ruleSaved)
        }
    }

    private func noteChanged(_ receipt: DictionaryPastMeetingFixReceipt) {
        CaptureLibraryChangeBroadcaster.shared.noteArtifactsChanged(
            transcriptURLs: receipt.changes.map { URL(fileURLWithPath: $0.path) }
        )
    }
}
