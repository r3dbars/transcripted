import Foundation

/// One text to embed for the index. `title` goes into the model's document
/// prompt; pass nil when the capture has no real title.
struct EmbeddingDocument: Sendable, Equatable {
    var title: String?
    var text: String

    init(title: String? = nil, text: String) {
        self.title = title
        self.text = text
    }
}

/// Names the vectors an embedder produces. A stored vector can only be
/// compared with a query vector from an embedder with the same identity, so
/// the index keys its vectors on `key` and re-embeds when it changes.
struct EmbeddingIdentity: Sendable, Equatable {
    /// The model file, for example "embeddinggemma-2-q8_0".
    let model: String
    /// Bumped when the prompt wording around the text changes.
    let promptVersion: Int
    let dimensions: Int

    var key: String { "\(model)/p\(promptVersion)/d\(dimensions)" }
}

/// Whether meaning search can run right now. Cheap to ask: it never starts
/// the embedding process.
enum EmbeddingAvailability: Sendable, Equatable {
    /// The model and the embedding program are both in place and verified.
    /// The process may still need a second to start on the first call.
    case ready
    /// The user has not downloaded the search model (or removed it).
    case modelMissing
    /// The embedding program is not installed next to this helper.
    case programMissing
    /// Something is in place but cannot be used: a failed signature or hash
    /// check, or a program too old to load the model. `reason` is a short
    /// plain sentence with no paths in it.
    case unusable(reason: String)
}

/// Turns text into unit-length vectors. Calls may start the shared embedding
/// process, so they can take a second the first time and can throw.
protocol PassageEmbedding: Sendable {
    var identity: EmbeddingIdentity { get }

    func availability() -> EmbeddingAvailability

    /// A unit-length vector of `identity.dimensions` floats for a search query.
    func embedQuery(_ text: String) async throws -> [Float]

    /// One unit-length vector per document, in the same order. Callers send
    /// at most `EmbeddingLimits.documentsPerCall` documents per call.
    func embedDocuments(_ documents: [EmbeddingDocument]) async throws -> [[Float]]

    /// Notes that a search wanted the model and it was not there, so the app
    /// can offer or start the download. Safe to call often.
    func noteModelWanted()

    /// True while the app's own large local LLM helper (such as Meeting
    /// Titles) is running, so background indexing yields instead of loading
    /// both helpers into RAM at once. Interactive search queries still run.
    func isYieldingToAppLLM() -> Bool
}

extension PassageEmbedding {
    func isYieldingToAppLLM() -> Bool { false }
}

/// An embedder error that can mean "the process is still starting, ask again
/// shortly" rather than "broken". Search pauses only briefly for it.
protocol EmbeddingStartupSignaling: Error {
    var isStillStarting: Bool { get }
}

enum EmbeddingLimits {
    static let documentsPerCall = 32
    /// A document longer than this many characters is cut before embedding.
    static let documentCharacters = 4_000
}
