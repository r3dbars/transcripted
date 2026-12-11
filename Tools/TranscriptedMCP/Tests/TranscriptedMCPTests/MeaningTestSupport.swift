import Foundation
@testable import transcripted_mcp

/// A deterministic stand-in for the embedding process. Each concept is a
/// list of words; a text's vector counts the words of each concept it holds,
/// plus a small constant on one extra axis so every text has a vector. Texts
/// that share a concept are close, texts that share none are far.
final class ConceptEmbedder: PassageEmbedding, @unchecked Sendable {
    static let pricing = ["cost", "costs", "pricing", "price", "expensive", "budget", "balked", "pushback", "afford"]
    static let travel = ["flight", "flights", "airport", "boarding", "layover", "itinerary"]
    static let garden = ["tomatoes", "seedlings", "compost", "watering", "greenhouse"]
    static let hiring = ["hire", "hiring", "candidate", "recruiter", "interview", "offer"]

    private let concepts: [[String]]
    let identity: EmbeddingIdentity

    init(
        concepts: [[String]] = [ConceptEmbedder.pricing, ConceptEmbedder.travel, ConceptEmbedder.garden, ConceptEmbedder.hiring],
        model: String = "concept-test"
    ) {
        self.concepts = concepts
        self.identity = EmbeddingIdentity(model: model, promptVersion: 1, dimensions: concepts.count + 3)
    }

    func availability() -> EmbeddingAvailability { .ready }

    func embedQuery(_ text: String) async throws -> [Float] { vector(text) }

    func embedDocuments(_ documents: [EmbeddingDocument]) async throws -> [[Float]] {
        documents.map { vector($0.text) }
    }

    func noteModelWanted() {}

    func vector(_ text: String) -> [Float] {
        var vector = [Float](repeating: 0, count: concepts.count + 3)
        vector[concepts.count] = 0.05
        for word in text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init) {
            for (axis, concept) in concepts.enumerated() where concept.contains(word) {
                vector[axis] += 1
            }
        }
        return VectorMath.normalized(vector)
    }
}
