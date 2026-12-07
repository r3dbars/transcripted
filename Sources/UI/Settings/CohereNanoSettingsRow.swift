import SwiftUI

struct CohereNanoSettingsRow: View {
    private enum Operation {
        case install, remove
    }

    @AppStorage(CohereNanoEngine.preferenceKey) private var isEnabled = false
    @State private var hasDownload = false
    @State private var operation: Operation?
    @State private var failure: String?
    @State private var confirmsRemoval = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Cohere Nano")
                        .font(LibraryTokens.rowTitle)
                    Text("Optional on-device dictation model · 528 MB")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 10)

                if let operation {
                    ProgressView(operation == .install ? "Preparing…" : "Removing…")
                        .controlSize(.small)
                } else if isEnabled {
                    Button("Turn Off") { turnOff() }
                } else {
                    if hasDownload {
                        Button("Remove Download") { confirmsRemoval = true }
                    }
                    Button(hasDownload ? "Prepare & Turn On" : "Download & Turn On") { operation = .install }
                        .accessibilityIdentifier("transcripted.settings.general.cohere-nano")
                }
            }

            if let failure {
                Text(failure)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 44)
        .overlay(alignment: .bottom) { SettingsRowHairline() }
        .confirmationDialog("Remove the Cohere Nano download?", isPresented: $confirmsRemoval) {
            Button("Remove Download", role: .destructive) { operation = .remove }
        } message: {
            Text("You can download the model again from Dictation settings.")
        }
        .task { hasDownload = await CohereNanoEngine.shared.hasDownload() }
        .task(id: operation) {
            if let operation { await perform(operation) }
        }
    }

    private func turnOff() {
        isEnabled = false
        failure = nil
        Task { await CohereNanoEngine.shared.unloadWhenDisabled() }
    }

    private func perform(_ action: Operation) async {
        failure = nil
        do {
            switch action {
            case .install:
                try await CohereNanoEngine.shared.installAndPrepare()
                try Task.checkCancellation()
                isEnabled = true
            case .remove:
                try await CohereNanoEngine.shared.removeDownload()
            }
        } catch {
            if Task.isCancelled, action == .install { await CohereNanoEngine.shared.unloadWhenDisabled() }
            if !Task.isCancelled {
                switch action {
                case .install:
                    failure = "Couldn’t prepare Nano. Check your connection and free disk space, then try again."
                case .remove:
                    failure = "Couldn’t remove the Nano download. Try again."
                }
            }
        }
        hasDownload = await CohereNanoEngine.shared.hasDownload()
        operation = nil
    }
}
