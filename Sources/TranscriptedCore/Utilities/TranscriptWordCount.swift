import Foundation

/// Word counts for saved transcripts and title gating. Spaced text counts one
/// word per whitespace-separated token. Chinese, Japanese, Thai, Lao, Khmer and
/// Myanmar are written without spaces, so a token holding those scripts is
/// split with the system word breaker instead of counting as one word.
public enum TranscriptWordCount {
    public static func count(_ text: String) -> Int {
        var total = 0
        for token in text.split(whereSeparator: \.isWhitespace) {
            guard token.unicodeScalars.contains(where: isUnspacedScript) else {
                total += 1
                continue
            }
            var words = 0
            token.enumerateSubstrings(
                in: token.startIndex..<token.endIndex,
                options: [.byWords, .substringNotRequired]
            ) { _, _, _, _ in
                words += 1
            }
            total += max(words, 1)
        }
        return total
    }

    static func isUnspacedScript(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0E00...0x0EFF,   // Thai, Lao
             0x1000...0x109F,   // Myanmar
             0x1780...0x17FF,   // Khmer
             0x3040...0x30FF,   // Hiragana, Katakana
             0x3400...0x4DBF,   // CJK Extension A
             0x4E00...0x9FFF,   // CJK Unified Ideographs
             0xF900...0xFAFF,   // CJK Compatibility Ideographs
             0xFF66...0xFF9F,   // Halfwidth Katakana
             0x20000...0x2FA1F: // CJK Extensions B and later
            return true
        default:
            return false
        }
    }
}
