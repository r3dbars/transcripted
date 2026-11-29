import Foundation

/// One input for the model: the prompt words the caller adds, then the
/// text. Only `text` is ever shortened to fit, except that a prompt too long
/// on its own is swapped for `plainPrefix` (a document's prompt without its
/// title).
struct EmbeddingPromptInput: Equatable, Sendable {
    var prefix: String
    var text: String
    var plainPrefix: String? = nil

    var full: String { prefix + text }
}

/// The prompts the model was trained with. The server adds nothing.
enum EmbeddingPrompts {
    /// A title longer than this many characters is cut.
    static let titleCharacters = 200
    static let untitledPrefix = "title: none | text: "

    static func query(_ question: String) -> EmbeddingPromptInput {
        EmbeddingPromptInput(prefix: "task: search result | query: ", text: cut(question))
    }

    static func document(_ document: EmbeddingDocument) -> EmbeddingPromptInput {
        let title = document.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else { return EmbeddingPromptInput(prefix: untitledPrefix, text: cut(document.text)) }
        let shown = title.count > titleCharacters ? String(title.prefix(titleCharacters)) : title
        return EmbeddingPromptInput(prefix: "title: \(shown) | text: ", text: cut(document.text), plainPrefix: untitledPrefix)
    }

    /// The first `EmbeddingLimits.documentCharacters` characters.
    static func cut(_ text: String) -> String {
        text.count > EmbeddingLimits.documentCharacters
            ? String(text.prefix(EmbeddingLimits.documentCharacters))
            : text
    }
}

enum EmbeddingWireError: Error, Equatable {
    /// The reply did not have the expected shape. `detail` is a fixed
    /// phrase, never response or input text.
    case badResponse(String)
}

enum EmbeddingWire {
    static func requestBody(_ inputs: [String]) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "input": inputs,
            "encoding_format": "float",
        ])
    }

    /// Unit-length vectors in input order, from a `/v1/embeddings` reply.
    /// Rejects a wrong count, a wrong or missing index, a wrong length, any
    /// non-finite value, and an all-zero vector.
    static func decodeEmbeddings(_ data: Data, expectedCount: Int, dimensions: Int) throws -> [[Float]] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = object["data"] as? [[String: Any]] else {
            throw EmbeddingWireError.badResponse("no data list")
        }
        guard items.count == expectedCount else { throw EmbeddingWireError.badResponse("wrong count") }
        var vectors = [[Float]?](repeating: nil, count: expectedCount)
        for (position, item) in items.enumerated() {
            let index = (item["index"] as? NSNumber)?.intValue ?? (items.count == 1 ? 0 : -1)
            guard (0..<expectedCount).contains(index), vectors[index] == nil else {
                throw EmbeddingWireError.badResponse(position == 0 ? "bad index" : "bad or repeated index")
            }
            guard let raw = item["embedding"] as? [Any], raw.count == dimensions else {
                throw EmbeddingWireError.badResponse("wrong length")
            }
            var values = [Float]()
            values.reserveCapacity(dimensions)
            for value in raw {
                guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
                    throw EmbeddingWireError.badResponse("not a number")
                }
                values.append(number.floatValue)
            }
            guard let unit = normalized(values) else { throw EmbeddingWireError.badResponse("not finite or zero") }
            vectors[index] = unit
        }
        return vectors.map { $0! }
    }

    /// Scales to length 1. Nil for any non-finite value or a zero vector.
    static func normalized(_ values: [Float]) -> [Float]? {
        var sum: Double = 0
        for value in values {
            guard value.isFinite else { return nil }
            sum += Double(value) * Double(value)
        }
        guard sum > 0, sum.isFinite else { return nil }
        let scale = Float(1 / sum.squareRoot())
        return values.map { $0 * scale }
    }

    // MARK: - Fitting the context

    /// Every token covers at least one byte, so an input this short in
    /// UTF-8 always fits and needs no token count.
    static func surelyFits(_ input: EmbeddingPromptInput, budget: Int) -> Bool {
        input.full.utf8.count + 8 <= budget
    }

    /// A shorter text for an input that came to `tokens` tokens against a
    /// budget of `budget`. Cuts in proportion with a 10% margin; never
    /// returns more characters than it got, and always at least drops one.
    static func shortened(_ input: EmbeddingPromptInput, tokens: Int, budget: Int) -> EmbeddingPromptInput {
        guard tokens > budget, !input.text.isEmpty else { return input }
        let ratio = Double(budget) / Double(tokens) * 0.9
        let keep = min(input.text.count - 1, max(0, Int(Double(input.text.count) * ratio)))
        var shorter = input
        shorter.text = String(input.text.prefix(keep))
        return shorter
    }

    /// The last resort: cut by UTF-8 bytes so the input surely fits. When
    /// the prompt alone leaves no room, the title is dropped first.
    static func cutToSurelyFit(_ input: EmbeddingPromptInput, budget: Int) -> EmbeddingPromptInput {
        var prefix = input.prefix
        var plain = input.plainPrefix
        if let fallback = plain, prefix.utf8.count + 8 >= budget {
            prefix = fallback
            plain = nil
        }
        var text = input.text
        let room = max(0, budget - 8 - prefix.utf8.count)
        while text.utf8.count > room, !text.isEmpty {
            let excess = text.utf8.count - room
            text = String(text.dropLast(max(1, excess / 4)))
        }
        return EmbeddingPromptInput(prefix: prefix, text: text, plainPrefix: plain)
    }

    static func tokenizeBody(_ content: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["content": content, "add_special": true])
    }

    static func decodeTokenCount(_ data: Data) throws -> Int {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = object["tokens"] as? [Any] else {
            throw EmbeddingWireError.badResponse("no token list")
        }
        return tokens.count
    }
}
