import Foundation

/// TinyASR replaces the open sentence on every partial. Only committed
/// words survive into the next sentence. Final text comes from the file pass.
struct TinyASROutput {
    struct Word: Decodable, Sendable {
        let text: String
        let start: Double
        let end: Double
        let join: Bool?

        var token: SpeechTimedToken {
            SpeechTimedToken(text: (join == true ? "" : " ") + text, startSeconds: start)
        }
    }

    private struct Event: Decodable {
        let type: String
        let words: [Word]?
        let open: [Word]?
        let tail: [Word]?
    }

    private var committed = ""

    static func text(_ words: [Word], after prefix: String = "") -> String {
        var result = prefix
        for word in words where !word.text.isEmpty {
            if !result.isEmpty && word.join != true { result += " " }
            result += word.text
        }
        return result
    }

    mutating func update(_ data: Data) throws -> String? {
        var result: String?
        for event in try JSONDecoder().decode([Event].self, from: data) {
            switch event.type {
            case "commit":
                committed = Self.text(event.words ?? [], after: committed)
                result = committed
            case "partial":
                result = Self.text((event.open ?? []) + (event.tail ?? []), after: committed)
            default: break
            }
        }
        return result
    }
}
