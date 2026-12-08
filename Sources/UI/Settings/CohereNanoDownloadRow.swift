import SwiftUI

/// Uninstall for Cohere Nano's on-demand download, shown under the Voice
/// model picker while another model is selected. Picking Nano again in the
/// picker downloads it again.
struct CohereNanoDownloadRow: View {
    @ObservedObject var router: STTRouter
    @State private var isRemoving = false
    @State private var confirmsRemoval = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Cohere Nano download")
                        .font(LibraryTokens.rowTitle)
                    Text("\(ModelCacheInventory.formattedByteCount(router.cohereNanoBytesOnDisk)) on this Mac. Not in use.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 10)

                if isRemoving {
                    ProgressView("Removing…")
                        .controlSize(.small)
                } else {
                    Button("Remove Download") { confirmsRemoval = true }
                        .accessibilityIdentifier("transcripted.settings.general.cohere-nano.remove")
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
        .overlay(alignment: .top) { SettingsRowHairline() }
        .confirmationDialog("Remove the Cohere Nano download?", isPresented: $confirmsRemoval) {
            Button("Remove Download", role: .destructive) { remove() }
        } message: {
            Text("Picking Cohere Nano as the Voice model downloads it again.")
        }
    }

    private func remove() {
        isRemoving = true
        failure = nil
        Task { @MainActor in
            defer { isRemoving = false }
            do {
                try await router.removeCohereNanoDownload()
            } catch {
                failure = "Couldn’t remove the Cohere Nano download. Try again when nothing is being transcribed."
            }
        }
    }
}
