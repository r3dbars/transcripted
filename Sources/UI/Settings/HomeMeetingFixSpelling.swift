import SwiftUI

/// What the "Fix spelling…" popover is about: the word that was selected.
struct HomeMeetingHeardWord: Identifiable, Equatable {
    let id = UUID()
    let heard: String
}

/// Small popover from a transcript line's right-click menu: the heard word,
/// the right spelling, and one save. With "past meetings too" it first says
/// how many meetings and spots change and asks; after saving it says how many
/// meetings changed and offers Undo. The words stay on this Mac. File work
/// runs off the main actor.
struct HomeMeetingFixSpellingPopover: View {
    let word: HomeMeetingHeardWord
    let transcriptURL: URL
    let onDone: () -> Void

    private enum Stage: Equatable {
        case editing
        case confirming(MisheardWordFix.Plan, DictionaryPastMeetingScan)
        case saved(DictionaryPastMeetingFixReceipt?)
        case undone
    }

    @State private var stage: Stage = .editing
    @State private var correct = ""
    @State private var alsoPast = false
    @State private var isWorking = false
    @State private var message: String?
    /// The "past meetings too" count, cancelled if the popover closes first,
    /// so a scan that finishes late never saves anything on its own.
    @State private var previewToken: ScanCancellationToken?
    @FocusState private var isFieldFocused: Bool

    private var trimmed: String { correct.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("Heard").foregroundStyle(.secondary)
                Text("\u{201C}\(word.heard)\u{201D}").fontWeight(.medium).lineLimit(2)
            }
            if stage == .editing {
                TextField("Correct spelling", text: $correct)
                    .textFieldStyle(.roundedBorder)
                    .focused($isFieldFocused)
                    .onSubmit(save)
                    .disabled(isWorking)
                Text(MisheardWordFixCopy.everyOccurrence(word.heard))
                    .font(LibraryTokens.small)
                    .foregroundStyle(LibraryTokens.ink3)
                    .fixedSize(horizontal: false, vertical: true)
                Toggle("Fix it in past meetings too", isOn: $alsoPast)
                    .disabled(isWorking)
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
        .onAppear { isFieldFocused = true }
        .onDisappear {
            previewToken?.cancel()
            previewToken = nil
        }
    }

    @ViewBuilder
    private var buttons: some View {
        switch stage {
        case .editing:
            Button("Save to Corrections", action: save)
                .keyboardShortcut(.defaultAction)
                .disabled(trimmed.isEmpty || trimmed == word.heard || isWorking)
        case .confirming(let plan, let scan):
            Button("Back") {
                stage = .editing
                message = nil
            }
            .disabled(isWorking)
            Button(DictionaryPastMeetingFixCopy.confirmAction(scan)) { commit(plan, alsoPast: true) }
                .keyboardShortcut(.defaultAction)
                .disabled(isWorking)
        case .saved(let receipt):
            if let receipt {
                Button(DictionaryPastMeetingFixCopy.undoAction) { undo(receipt) }
                    .disabled(isWorking)
            }
            Button("Done", action: onDone)
                .keyboardShortcut(.defaultAction)
        case .undone:
            Button("Done", action: onDone)
                .keyboardShortcut(.defaultAction)
        }
    }

    private func save() {
        guard stage == .editing, !isWorking else { return }
        let plan: MisheardWordFix.Plan
        switch MisheardWordFix.plan(heard: word.heard, correct: trimmed) {
        case .failure(let refusal):
            message = MisheardWordFixCopy.refusal(refusal, heard: word.heard)
            return
        case .success(let checked):
            plan = checked
        }
        guard alsoPast else {
            commit(plan, alsoPast: false)
            return
        }
        isWorking = true
        message = MisheardWordFixCopy.counting
        let token = ScanCancellationToken()
        previewToken = token
        Task {
            let scan = await Task.detached(priority: .userInitiated) {
                MisheardWordFix.preview(plan, meetingsDirectory: MeetingStoragePaths.transcriptsFolder) {
                    token.isCancelled
                }
            }.value
            guard !token.isCancelled else { return }
            previewToken = nil
            isWorking = false
            message = nil
            if let scan {
                stage = .confirming(plan, scan)
                message = MisheardWordFixCopy.confirm(plan, scan: scan)
            } else {
                commit(plan, alsoPast: true)
            }
        }
    }

    private func commit(_ plan: MisheardWordFix.Plan, alsoPast: Bool) {
        guard !isWorking else { return }
        isWorking = true
        message = nil
        let url = transcriptURL
        Task {
            let outcome = await Task.detached(priority: .userInitiated) {
                MisheardWordFix.save(
                    plan, fixingMeetingAt: url, alsoPastMeetings: alsoPast,
                    meetingsDirectory: MeetingStoragePaths.transcriptsFolder, backups: .default()
                )
            }.value
            isWorking = false
            switch outcome {
            case .saved(let receipt, let openMeetingUpdated):
                if let receipt {
                    CaptureLibraryChangeBroadcaster.shared.noteArtifactsChanged(
                        transcriptURLs: receipt.changes.map { URL(fileURLWithPath: $0.path) }
                    )
                }
                stage = .saved(receipt)
                message = MisheardWordFixCopy.saved(receipt: receipt, openMeetingUpdated: openMeetingUpdated)
            case .differentSpellingExists:
                stage = .editing
                message = MisheardWordFixCopy.differentSpelling
            case .full(let problem):
                stage = .editing
                message = problem
            case .notSaved:
                stage = .editing
                message = MisheardWordFixCopy.notSaved
            }
        }
    }

    private func undo(_ receipt: DictionaryPastMeetingFixReceipt) {
        guard !isWorking else { return }
        isWorking = true
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                DictionaryPastMeetingFix.undo(
                    receipt, meetingsDirectory: MeetingStoragePaths.transcriptsFolder, backups: .default()
                )
            }.value
            isWorking = false
            if !result.restoredURLs.isEmpty {
                CaptureLibraryChangeBroadcaster.shared.noteArtifactsChanged(transcriptURLs: result.restoredURLs)
            }
            // Busy meetings keep their backups; Undo stays so it can try again.
            stage = result.remaining.map { .saved($0) } ?? .undone
            message = MisheardWordFixCopy.undone(result)
        }
    }
}
