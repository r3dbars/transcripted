import Foundation
import Testing
@testable import TranscriptedWritingCore

/// Some Unicode scalars (the `Prepend` class, like U+0600 ARABIC NUMBER SIGN)
/// join the character after them into one grapheme cluster. Text comparison
/// by grapheme cluster then misses an ASCII secret that starts right after
/// one, while the redaction regexes, which work on UTF-16, still match it.
/// Every secret the regexes catch must be redacted no matter what comes
/// directly before it.
@Suite("Secrets right after a joining scalar are still redacted")
struct SecretRulesPrependScalarTests {
    private static let prefixes = ["\u{0600}", "\u{06DD}", "\u{070F}", "\u{110BD}"]

    private static let sampleOpenAIKey = "sk-" + "12345678901234567890"

    private static let secrets: [(name: String, value: String, token: String)] = [
        ("OpenAI-shaped key", sampleOpenAIKey, "⟨redacted:api-key⟩"),
        ("AWS access key", "AKIA" + "IOSFODNN7EXAMPLE", "⟨redacted:api-key⟩"),
        ("GitHub token", "ghp_" + "123456789012345678901234567890123456", "⟨redacted:api-key⟩"),
        ("JWT", "eyJhbGciOiJIUzI1NiJ9." + "eyJzdWIiOiIxIn0.c2ln", "⟨redacted:jwt⟩"),
        (
            "PEM block",
            "-----BEGIN " + "PRIVATE KEY-----\nMIIBVQIBADANBgkqhkiG9w0B\n-----END " + "PRIVATE KEY-----",
            "⟨redacted:pem⟩"
        ),
    ]

    private static var cases: [(prefix: String, name: String, value: String, token: String)] {
        prefixes.flatMap { prefix in secrets.map { (prefix, $0.name, $0.value, $0.token) } }
    }

    /// Exact UTF-16 search, so the check itself can't be fooled by grapheme
    /// clustering the way `String.contains` can.
    private static func containsExactly(_ haystack: String, _ needle: String) -> Bool {
        (haystack as NSString).range(of: needle, options: .literal).location != NSNotFound
    }

    @Test("SecretRules redacts the secret", arguments: cases)
    func secretRulesRedact(_ item: (prefix: String, name: String, value: String, token: String)) {
        let text = item.prefix + item.value + " done"
        let clean = SecretRules.scrub(text).clean
        #expect(!Self.containsExactly(clean, item.value), "\(item.name) leaked")
        #expect(Self.containsExactly(clean, item.token), "\(item.name) not redacted")
    }

    @Test("Saved writing redacts the secret", arguments: cases)
    func writingScrubberRedacts(_ item: (prefix: String, name: String, value: String, token: String)) {
        let text = "note " + item.prefix + item.value + " done"
        let result = WritingSecretScrubber.scrub(text, appBundleIdentifier: "com.apple.TextEdit")
        #expect(!Self.containsExactly(result.clean, item.value), "\(item.name) leaked")
        #expect(!result.kinds.isEmpty)
    }

    @Test("An old token right after a joining scalar is not counted as new", arguments: prefixes)
    func oldTokenAfterJoiningScalar(prefix: String) {
        let old = WritingSecretScrubber.token(for: .password)
        let text = prefix + old + " " + Self.sampleOpenAIKey
        let result = WritingSecretScrubber.scrub(text, appBundleIdentifier: "com.apple.TextEdit")
        #expect(Self.containsExactly(result.clean, prefix + old))
        #expect(!Self.containsExactly(result.clean, Self.sampleOpenAIKey))
        #expect(result.kinds == [.apiKey])
    }
}
