import SwiftUI

/// Uninstall for an on-demand Cohere model download, shown under the Voice
/// model picker while another model is selected. Picking it again in the
/// picker downloads it again.
struct CohereNanoDownloadRow: View {
    @ObservedObject var router: STTRouter
    let variant: CohereModelVariant
    /// Lets Storage measure again once the download is gone.
    var onRemoved: () -> Void = {}
    @State private var isRemoving = false
    @State private var confirmsRemoval = false
    @State private var failure: String?

    private var title: String { variant.modelChoice.title }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(title) download")
                        .font(LibraryTokens.rowTitle)
                    Text("\(ModelCacheInventory.formattedByteCount(router.cohereBytesOnDisk(for: variant))) on this Mac. Not in use.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 10)

                if isRemoving {
                    ProgressView("Removing…")
                        .controlSize(.small)
                } else {
                    Button("Remove Download") { confirmsRemoval = true }
                        .accessibilityIdentifier("transcripted.settings.general.\(variant.rawValue).remove")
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
        .confirmationDialog("Remove the \(title) download?", isPresented: $confirmsRemoval) {
            Button("Remove Download", role: .destructive) { remove() }
        } message: {
            Text("Picking \(title) as the Voice model downloads it again.")
        }
    }

    private func remove() {
        isRemoving = true
        failure = nil
        Task { @MainActor in
            defer { isRemoving = false }
            do {
                try await router.removeCohereDownload(for: variant)
                onRemoved()
            } catch {
                failure = "Couldn’t remove the \(title) download. Try again when nothing is being transcribed."
            }
        }
    }
}
