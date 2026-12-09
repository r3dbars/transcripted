import AppKit
import SwiftUI

/// The word selected in a transcript line, read the way Cmd-C would: a
/// selectable SwiftUI `Text` doesn't expose its selection, so ask the responder
/// chain to copy, read that, and put the user's clipboard back as it was.
@MainActor
enum HomeMeetingSelectedText {
    static func current() -> String? {
        let board = NSPasteboard.general
        let saved: [[(NSPasteboard.PasteboardType, Data)]] = (board.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
        let before = board.changeCount
        guard NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil),
              board.changeCount != before else { return nil }
        let selection = board.string(forType: .string)
        board.clearContents()
        let items = saved.map { entries -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in entries { item.setData(data, forType: type) }
            return item
        }
        if !items.isEmpty { board.writeObjects(items) }
        return selection
    }
}

/// What the "Fix spelling…" popover is about: the word that was selected.
struct HomeMeetingHeardWord: Identifiable, Equatable {
    let id = UUID()
    let heard: String
}

/// Small popover from a transcript line's right-click menu: the heard word, the
/// right spelling, and one save. The words stay on this Mac.
struct HomeMeetingFixSpellingPopover: View {
    let word: HomeMeetingHeardWord
    let transcriptURL: URL
    let onDone: () -> Void

    @State private var correct = ""
    @State private var alsoPast = false
    @State private var isSaving = false
    @State private var message: String?
    @FocusState private var isFieldFocused: Bool

    private var trimmed: String { correct.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("Heard").foregroundStyle(.secondary)
                Text("\u{201C}\(word.heard)\u{201D}").fontWeight(.medium).lineLimit(2)
            }
            TextField("Correct spelling", text: $correct)
                .textFieldStyle(.roundedBorder)
                .focused($isFieldFocused)
                .onSubmit(save)
            Toggle("Fix it in past meetings too", isOn: $alsoPast)
            if let message {
                Text(message).font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Save to Corrections", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmed.isEmpty || trimmed == word.heard || isSaving)
            }
        }
        .padding(14)
        .frame(width: 300)
        .onAppear { isFieldFocused = true }
    }

    private func save() {
        guard !trimmed.isEmpty, trimmed != word.heard, !isSaving else { return }
        isSaving = true
        message = nil
        let heard = word.heard
        let correct = trimmed
        let url = transcriptURL
        let alsoPast = alsoPast
        Task {
            let outcome = await Task.detached(priority: .userInitiated) {
                MisheardWordFix.save(
                    heard: heard, correct: correct, fixingMeetingAt: url, alsoPastMeetings: alsoPast,
                    meetingsDirectory: MeetingStoragePaths.transcriptsFolder, backups: .default()
                )
            }.value
            isSaving = false
            switch outcome {
            case .saved(let changed):
                if !changed.isEmpty { CaptureLibraryChangeBroadcaster.shared.noteArtifactsChanged(transcriptURLs: changed) }
                onDone()
            case .differentSpellingExists:
                message = "Corrections already has a different spelling for this word."
            case .invalidWords:
                message = "That spelling can\u{2019}t be saved as a correction."
            case .notSaved:
                message = "Couldn\u{2019}t save to Corrections. Try again."
            }
        }
    }
}
