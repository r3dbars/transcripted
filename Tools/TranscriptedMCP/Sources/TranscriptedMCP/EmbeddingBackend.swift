import Foundation

/// Where the helper gets its embedder. Placeholder until the shared embedding
/// process lands: it reports that the program is missing, so search stays on
/// word matching.
enum EmbeddingBackend {
    /// `supportRoot` is the app's Application Support folder (the one that
    /// holds `models/` and `mcp/`).
    static func shared(supportRoot: URL) -> any PassageEmbedding {
        MissingEmbedder()
    }
}

private struct MissingEmbedder: PassageEmbedding {
    struct Unavailable: Error {}

    let identity = EmbeddingIdentity(model: "embeddinggemma-2-q8_0", promptVersion: 1, dimensions: 768)

    func availability() -> EmbeddingAvailability { .programMissing }
    func embedQuery(_ text: String) async throws -> [Float] { throw Unavailable() }
    func embedDocuments(_ documents: [EmbeddingDocument]) async throws -> [[Float]] { throw Unavailable() }
    func noteModelWanted() {}
}
