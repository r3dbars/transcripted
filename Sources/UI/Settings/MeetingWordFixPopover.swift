import SwiftUI

/// State for the small popover that opens when a word in an open meeting's
/// transcript is clicked: fix that one spot, optionally add the fix to
/// Corrections, then offer the same "fix N past meetings" line the
/// Corrections editor shows. File work runs off the main actor.
@MainActor
final class MeetingWordFixModel: ObservableObject {
    enum Phase: Equatable {
        case editing
        case working
        case fixed
        case undone
        case failed(String)
    }

    let spot: MeetingWordFixSpot
    let transcriptURL: URL
    /// The Corrections past-meetings model, with one row: this fix.
    let pastMeetings: DictionaryPastMeetingsModel

    @Published var replacement: String
    @Published var addToCorrections = true
    @Published private(set) var phase: Phase = .editing
    @Published private(set) var correctionsNote: String?
    @Published private(set) var pastRow: DictionaryPastMeetingsRow?

    private var receipt: DictionaryPastMeetingFixReceipt?
    private var addedEntry: CustomDictionaryEntry?
    private let backups: @Sendable () -> DictionaryPastMeetingBackupStore
    private let commit: @Sendable (_ change: (String) throws -> String?) throws -> String

    init(
        spot: MeetingWordFixSpot,
        transcriptURL: URL,
        savedCorrections: [CustomDictionaryEntry] = CustomDictionaryPreferences.entries(),
        pastMeetings: DictionaryPastMeetingsModel? = nil,
        backups: @escaping @Sendable () -> DictionaryPastMeetingBackupStore = { .default() },
        commit: @escaping @Sendable (_ change: (String) throws -> String?) throws -> String = {
            try CustomDictionaryPreferences.commit($0)
        }
    ) {
        self.spot = spot
        self.transcriptURL = transcriptURL
        self.pastMeetings = pastMeetings ?? DictionaryPastMeetingsModel()
        self.backups = backups
        self.commit = commit
        // A word Corrections already knows starts with its saved fix.
        let key = CustomDictionaryFormat.matchKey(spot.word)
        self.replacement = savedCorrections
            .first { CustomDictionaryFormat.matchKey($0.spoken) == key && $0.replacement != $0.spoken }?
            .replacement ?? spot.word
    }

    var cleanedReplacement: String? {
        MeetingTranscriptWordFix.cleanedReplacement(replacement, for: spot.word)
    }

    var canApply: Bool {
        cleanedReplacement != nil && (phase == .editing || isFailed)
    }

    private var isFailed: Bool {
        if case .failed = phase { return true }
        return false
    }

    func editAgain() {
        if isFailed { phase = .editing }
    }

    func apply() {
        guard canApply, let cleaned = cleanedReplacement else { return }
        phase = .working
        let spot = self.spot
        let url = transcriptURL
        let backups = self.backups
        let commit = self.commit
        let entry = CustomDictionaryEntry(spoken: spot.word, replacement: cleaned)
        let alsoAdd = addToCorrections
        Task { [weak self] in
            let (fix, saved) = await Task.detached(priority: .userInitiated) {
                () -> (Result<DictionaryPastMeetingFixReceipt, MeetingTranscriptWordFix.Failure>, CustomDictionaryApproval.Outcome?) in
                let fix = MeetingTranscriptWordFix.apply(spot, replacement: cleaned, meetingAt: url, backups: backups())
                guard case .success = fix, alsoAdd else { return (fix, nil) }
                return (fix, CustomDictionaryApproval.add([entry], commit: commit))
            }.value
            guard let self else { return }
            switch fix {
            case .failure(let failure):
                self.phase = .failed(failure.message)
                return
            case .success(let receipt):
                self.receipt = receipt
                self.phase = .fixed
                // The open card re-reads its transcript on this, so the
                // screen shows the fix.
                CaptureLibraryChangeBroadcaster.shared.noteArtifactsChanged(transcriptURLs: [url])
            }
            guard let saved else { return }
            self.correctionsNote = MeetingWordFixCopy.correctionsNote(saved, entry: entry)
            if case .saved(let added, let conflicts) = saved, conflicts == 0 {
                if added > 0 { self.addedEntry = entry }
                // Same offer as the Corrections editor: other spots and other
                // meetings this rule would still change.
                let row = DictionaryPastMeetingsRow(id: UUID(), entry: entry)
                self.pastRow = row
                self.pastMeetings.update(rows: [row], delay: .zero)
            }
        }
    }

    func undo() {
        guard phase == .fixed, let receipt else { return }
        phase = .working
        let url = transcriptURL
        let backups = self.backups
        let commit = self.commit
        let added = addedEntry
        Task { [weak self] in
            let (result, removedRule) = await Task.detached(priority: .userInitiated) { () -> (DictionaryPastMeetingUndoResult, Bool) in
                let result = DictionaryPastMeetingFix.undo(
                    receipt,
                    meetingsDirectory: url.deletingLastPathComponent(),
                    backups: backups()
                )
                guard !result.restoredURLs.isEmpty, let added else { return (result, false) }
                var removed = false
                _ = try? commit { current in
                    let next = MeetingTranscriptWordFix.removingAddedCorrection(added, from: current)
                    removed = next != nil
                    return next
                }
                return (result, removed)
            }.value
            guard let self else { return }
            if result.restoredURLs.isEmpty {
                self.receipt = result.remaining ?? receipt
                self.phase = .failed(DictionaryPastMeetingFixCopy.undone(result) ?? MeetingTranscriptWordFix.Failure.couldNotWrite.message)
                return
            }
            CaptureLibraryChangeBroadcaster.shared.noteArtifactsChanged(transcriptURLs: result.restoredURLs)
            self.receipt = nil
            self.addedEntry = nil
            self.pastRow = nil
            self.correctionsNote = MeetingWordFixCopy.undoneCorrection(removed: removedRule)
            self.phase = .undone
        }
    }
}

/// The popover itself. Small on purpose: the word, one field, one checkbox.
struct MeetingWordFixPopover: View {
    @ObservedObject var model: MeetingWordFixModel
    @ObservedObject var pastMeetings: DictionaryPastMeetingsModel
    let onClose: () -> Void

    @FocusState private var isFieldFocused: Bool
    @State private var isConfirmingPastFix = false

    init(model: MeetingWordFixModel, onClose: @escaping () -> Void) {
        self.model = model
        self.pastMeetings = model.pastMeetings
        self.onClose = onClose
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(MeetingWordFixCopy.title(model.spot.word))
                .font(LibraryTokens.body.weight(.semibold))
                .foregroundStyle(LibraryTokens.ink)
                .lineLimit(1)

            switch model.phase {
            case .editing, .failed:
                editor
            case .working:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(DictionaryPastMeetingFixCopy.fixing)
                }
                .font(LibraryTokens.meta)
                .foregroundStyle(LibraryTokens.ink2)
            case .fixed:
                fixedBody
            case .undone:
                note(MeetingWordFixCopy.undone)
                if let extra = model.correctionsNote { note(extra) }
                closeRow(title: "Done")
            }
        }
        .padding(14)
        .frame(width: 300, alignment: .leading)
        .accessibilityIdentifier("transcripted.home.meeting.word-fix")
    }

    @ViewBuilder
    private var editor: some View {
        TextField(MeetingWordFixCopy.fieldPlaceholder, text: $model.replacement)
            .textFieldStyle(.roundedBorder)
            .focused($isFieldFocused)
            .onSubmit { model.apply() }
            .onChange(of: model.replacement) { _, _ in model.editAgain() }
            .onAppear { isFieldFocused = true }
            .accessibilityIdentifier("transcripted.home.meeting.word-fix.field")

        VStack(alignment: .leading, spacing: 2) {
            Toggle(MeetingWordFixCopy.addToCorrections, isOn: $model.addToCorrections)
                .toggleStyle(.checkbox)
                .font(LibraryTokens.meta)
                .accessibilityIdentifier("transcripted.home.meeting.word-fix.add-to-corrections")
            Text(MeetingWordFixCopy.addToCorrectionsHint(model.spot.word, model.cleanedReplacement))
                .font(LibraryTokens.meta)
                .foregroundStyle(LibraryTokens.ink3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 20)
                .opacity(model.addToCorrections ? 1 : 0.5)
        }

        if case .failed(let message) = model.phase {
            Text(message)
                .font(LibraryTokens.meta)
                .foregroundStyle(LibraryTokens.attention)
                .fixedSize(horizontal: false, vertical: true)
        }

        HStack {
            Spacer()
            Button("Cancel", action: onClose)
                .keyboardShortcut(.cancelAction)
            Button(MeetingWordFixCopy.fixAction) { model.apply() }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canApply)
                .accessibilityIdentifier("transcripted.home.meeting.word-fix.apply")
        }
    }

    @ViewBuilder
    private var fixedBody: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(LibraryTokens.ink2)
            Text(MeetingWordFixCopy.fixed)
                .font(LibraryTokens.meta)
                .foregroundStyle(LibraryTokens.ink2)
            Spacer(minLength: 8)
            Button(DictionaryPastMeetingFixCopy.undoAction) { model.undo() }
                .accessibilityIdentifier("transcripted.home.meeting.word-fix.undo")
        }

        if let extra = model.correctionsNote { note(extra) }

        if let row = model.pastRow, let state = pastMeetings.lineState(for: row) {
            if isConfirmingPastFix, let entry = row.entry, let scan = pastMeetings.scan(for: row) {
                pastFixConfirmation(row: row, entry: entry, scan: scan)
            } else {
                DictionaryPastMeetingsLine(
                    state: state,
                    isPending: pastMeetings.isPending(row),
                    onFix: {
                        if case .found(_, _, false) = state {
                            // First fix for this correction: confirm with the count.
                            isConfirmingPastFix = true
                        } else {
                            pastMeetings.fix(row: row)
                        }
                    },
                    onUndo: { pastMeetings.undo(row: row) }
                )
            }
        }

        closeRow(title: "Done")
    }

    private func pastFixConfirmation(
        row: DictionaryPastMeetingsRow,
        entry: CustomDictionaryEntry,
        scan: DictionaryPastMeetingScan
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(DictionaryPastMeetingFixCopy.confirmTitle(scan))
                .font(LibraryTokens.meta.weight(.semibold))
            Text(DictionaryPastMeetingFixCopy.confirmMessage(entry, scan: scan))
                .font(LibraryTokens.meta)
                .foregroundStyle(LibraryTokens.ink2)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { isConfirmingPastFix = false }
                Button(DictionaryPastMeetingFixCopy.confirmAction(scan)) {
                    isConfirmingPastFix = false
                    pastMeetings.fix(row: row)
                }
                .accessibilityIdentifier("transcripted.home.meeting.word-fix.fix-past-meetings")
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(LibraryTokens.meta)
            .foregroundStyle(LibraryTokens.ink2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func closeRow(title: String) -> some View {
        HStack {
            Spacer()
            Button(title, action: onClose)
                .keyboardShortcut(.defaultAction)
        }
    }
}
