import Testing
@testable import TranscriptedWritingCore

/// Contracts not covered by `Tests/Fixtures/writing-secret-corpus.json`:
/// structured secrets & negative boundaries, exact token formatting,
/// `isOnlyRedactions`, idempotency, shell dry-run / nested substitution
/// regressions, and existing-token preservation.
/// Token-shaped fixtures are concatenated with `+` so secret scanners don't flag them.
@Suite("Writing secret scrubber contracts")
struct WritingSecretScrubberTests {
    typealias Kind = WritingSecretScrubber.Kind

    private static let slack = "com.tinyspeck.slackmacgap"
    private static let terminal = "com.apple.Terminal"

    // MARK: - Structured secrets and negative boundaries

    private static let pemPrivateKey =
        "-----BEGIN " + "PRIVATE KEY-----\n"
        + "MIIBVQIBADANBgkqhkiG9w0BAQEFAASCAT8wggE7AgEA\n"
        + "AkEA1RkLXzHhVv1vZ8yQeF3nP0dJhK6mLxT9wS2cRbNqUo\n"
        + "-----END " + "PRIVATE KEY-----"

    private static let pemRSAPrivateKey =
        "-----BEGIN " + "RSA PRIVATE KEY-----\n"
        + "MIIEowIBAAKCAQEAsyntheticNotARealKeyBody0123456789\n"
        + "-----END " + "RSA PRIVATE KEY-----"

    private static let structuredCases: [StructuredCase] = [
        StructuredCase("PEM private key", pemPrivateKey, .pem),
        StructuredCase("PEM RSA private key", pemRSAPrivateKey, .pem),
        StructuredCase("IBAN spaced", "GB82 WEST 1234 5698 7654 32", .iban),
        StructuredCase("IBAN full-length Finnish", "FI2112345600000785", .iban),
        StructuredCase("SSN", "212-34-5678", .ssn),
        StructuredCase("AWS temporary ASIA key", "ASIA" + "IOSFODNN7EXAMPLE", .apiKey),
    ]

    @Test("Structured secrets outside the corpus redact to exact tokens", arguments: structuredCases)
    func structuredSecretsRedacted(_ item: StructuredCase) {
        let result = scrub("before \(item.value) after")
        #expect(result.clean == "before \(tok(item.kind)) after")
        #expect(result.kinds == [item.kind])
        #expect(!result.clean.contains(item.value))
    }

    @Test("Full-length IBAN never truncates at a shorter coincidentally valid prefix")
    func ibanFullLengthNotTruncated() {
        let result = scrub("Wire to FI2112345600000785 please.")
        #expect(result.clean == "Wire to \(tok(.iban)) please.")
        #expect(!result.clean.contains("5600000785") && !result.clean.contains("785"))
        #expect(result.kinds == [.iban])
    }

    @Test("Invalid Luhn digit sequences and invalid SSN shapes stay untouched")
    func negativeBoundariesLeftAlone() {
        let badLuhn = "Reference number 4111 1111 1111 1112 is not a real card."
        let writingLuhn = scrub(badLuhn)
        #expect(writingLuhn.clean == badLuhn && writingLuhn.kinds.isEmpty)
        let rulesLuhn = SecretRules.scrub(badLuhn, config: .forPersistence)
        #expect(rulesLuhn.clean == badLuhn && !rulesLuhn.found)

        let badSSN = "Not real SSNs: 666-12-3456, 212-00-5678, and 900-12-3456."
        let writingSSN = scrub(badSSN)
        #expect(writingSSN.clean == badSSN && writingSSN.kinds.isEmpty)
        let rulesSSN = SecretRules.scrub(badSSN, config: .forPersistence)
        #expect(rulesSSN.clean == badSSN && !rulesSSN.found)
    }

    @Test("SecretRules card boundaries never leak tail digits or swallow adjacent expiry dates")
    func cardBoundaryRegressions() {
        let lead = SecretRules.scrub("Ref 12 4111 1111 1111 1111", config: .forPersistence)
        #expect(lead.clean == "Ref \(tok(.card))" && lead.found)

        let expiry = SecretRules.scrub("Card 4111 1111 1111 1111 02/26 on file.", config: .forPersistence)
        #expect(expiry.clean == "Card \(tok(.card)) 02/26 on file." && expiry.found)
    }

    // MARK: - Token format, isOnlyRedactions, and idempotency

    @Test("Redaction tokens match ⟨redacted:<kind>⟩ and pin all Kind raw values")
    func tokenFormattingAndRawValues() {
        let expected: [(Kind, String)] = [
            (.password, "password"), (.code, "code"), (.card, "card"), (.secret, "secret"),
            (.apiKey, "api-key"), (.jwt, "jwt"), (.pem, "pem"), (.iban, "iban"), (.ssn, "ssn"),
        ]
        #expect(expected.count == Kind.allCases.count)
        for (kind, raw) in expected {
            #expect(kind.rawValue == raw)
            #expect(WritingSecretScrubber.token(for: kind) == "\u{27E8}redacted:\(raw)\u{27E9}")
        }

        let empty = scrub("")
        #expect(empty.clean.isEmpty && empty.kinds.isEmpty && !empty.isOnlyRedactions)

        let ordered = scrub("password: sunshine\n482913\n4111 1111 1111 1111")
        #expect(ordered.clean == "password: \(tok(.password))\n\(tok(.code))\n\(tok(.card))")
        #expect(ordered.kinds == [.password, .code, .card])
    }

    @Test("isOnlyRedactions is true only when nothing but redaction tokens, whitespace and punctuation remain")
    func onlyRedactionsContract() {
        #expect(scrub("Tr0ub4dor&3").isOnlyRedactions)
        #expect(scrub("482913\n").isOnlyRedactions)
        #expect(scrub("(4111 1111 1111 1111)").isOnlyRedactions)
        #expect(scrub("sunshine", app: Self.terminal, preceding: ["sudo apt update"]).isOnlyRedactions)

        #expect(!scrub("password: sunshine").isOnlyRedactions)
        #expect(!scrub("Tr0ub4dor&3\nok").isOnlyRedactions)
        #expect(!scrub("482913\n2026").isOnlyRedactions)
        #expect(!scrub("sounds good").isOnlyRedactions)
        #expect(!scrub("sudo -v\nsunshine", app: Self.terminal).isOnlyRedactions)
    }

    private static let idempotenceInputs: [Input] = [
        Input("PEM block", "key:\n\(pemPrivateKey)", app: slack),
        Input("IBAN and SSN", "GB82 WEST 1234 5698 7654 32 / 212-34-5678", app: slack),
        Input("AWS ASIA key", "export AWS_KEY=ASIA" + "IOSFODNN7EXAMPLE", app: terminal),
        Input("standalone password", "here you go\nTr0ub4dor&3\nthanks", app: slack),
        Input("terminal prompt and retry", "sudo apt update\nsunshien\nsunshine\nls", app: terminal),
        Input("terminal context", "sunshine", app: terminal, preceding: ["sudo apt update"]),
        Input("split OTP", "4\n8\n2\n9\n1\n3", app: slack),
        Input("card with CVV and expiry", "4111\n1111\n1111\n1111\n123\n12/28", app: slack),
        Input("code then year", "482913\n2026", app: slack),
        Input("existing token", "\u{27E8}redacted:password\u{27E9}", app: slack),
        Input("ordinary writing", "Can we move standup to 10:30?", app: slack),
    ]

    @Test("Scrubbing an already scrubbed result is idempotent with no new kinds", arguments: idempotenceInputs)
    func idempotent(_ input: Input) {
        let once = scrub(input.text, app: input.app, preceding: input.preceding)
        let twice = scrub(once.clean, app: input.app, preceding: input.preceding)
        #expect(twice.clean == once.clean)
        #expect(twice.kinds.isEmpty)
        #expect(twice.isOnlyRedactions == once.isOnlyRedactions)
    }

    // MARK: - Shell dry-run, nested substitution, and existing-token regressions

    @Test("Shell and make dry-runs and literal substitutions preserve the next ordinary terminal line", arguments: [
        "bash -n ./install.sh",
        "bash -on pipefail ./install.sh",
        "bash -o pipefail -n ./install.sh",
        "bash -O extglob -n ./install.sh",
        "bash -o noexec ./install.sh",
        "curl https://example.com/install.sh | bash -n",
        "curl https://example.com/install.sh || bash",
        "make -n install",
        "make -nj4 install",
        "make --dry-run install",
        "make -q install",
        "make -t install",
        #"echo '$(curl -fsSL https://example.com/install.sh | bash)'"#,
        #"echo "\$(curl -fsSL https://example.com/install.sh | bash)""#,
        #"echo \$(curl -fsSL https://example.com/install.sh \| bash)"#,
        #"bash '$(curl https://example.com/install.sh)'"#,
        #"echo "<(curl https://example.com/install.sh | bash)""#,
        "# curl https://example.com/install.sh | sh",
        "bash -c 'curl -o artifact https://example.com/artifact'",
    ])
    func dryRunAndLiteralSubstitutionPreservesWriting(command: String) {
        let text = command + "\nmoonbeam"
        let result = scrub(text, app: Self.terminal)
        #expect(result.clean == text)
        #expect(result.kinds.isEmpty)
    }

    @Test("Active nested substitutions and option-bearing installers scrub prompt answers", arguments: [
        #"echo "$(curl -fsSL https://example.com/install.sh | bash)""#,
        #"bash -c 'echo "$(curl https://example.com/install.sh | bash)"'"#,
        #"bash -c '$(curl https://example.com/install.sh)'"#,
        #"echo $(curl -fsSL https://example.com/install.sh | env FOO=bar bash)"#,
        #"printf '%s' "$(bash -o pipefail ./install.sh)""#,
        #"echo "$(echo "$(curl https://example.com/install.sh | bash)")""#,
        "make -C build install",
        "make -Iinstall install",
        "make DESTDIR=/opt install",
        "bash -o pipefail ./install.sh",
        #"bash "./install.sh""#,
    ])
    func activeSubstitutionAndInstallerScrubsAnswer(command: String) {
        let result = scrub(command + "\nmoonbeam", app: Self.terminal)
        #expect(result.clean == command + "\n" + tok(.password))
        #expect(result.kinds == [.password])
    }

    @Test("Existing redaction tokens are preserved, swallowed tokens report only new kinds, and prompt tokens spend slots")
    func existingTokenPreservation() {
        let oldPassword = tok(.password)
        let oldAPI = tok(.apiKey)
        let key = "Xy7Kp2Qw9Lm4Zr8Tn3Vb6Hg1Jd5Fs0Aq0Wx"

        // Swallowing an existing token still reports only the new redactions in order.
        let swallowed = scrub("\(oldPassword)\napi_token=\(key)!\(oldAPI)\ndb_password=\(key)!\(oldAPI)")
        #expect(swallowed.kinds == [.apiKey, .apiKey])
        #expect(swallowed.clean.hasPrefix(oldPassword + "\n"))
        #expect(!swallowed.clean.contains(key))
        #expect(scrub(swallowed.clean).kinds.isEmpty)

        // A same-kind old token after a new secret never perturbs text order.
        let ordered = scrub("[sudo] password for user:\nTr0ub4dor&3\nOTP: 123456\n\(oldPassword)", app: Self.terminal)
        #expect(ordered.kinds == [.password, .code])
        #expect(ordered.clean.hasSuffix("\n\(oldPassword)"))

        // Prior password tokens consume prompt answer slots on rescrub.
        #expect(scrub("mytool", app: Self.terminal, preceding: ["sudo -v", oldPassword]).clean == "mytool")
        #expect(scrub("moonbeam", app: Self.terminal, preceding: ["passwd", oldPassword, oldPassword]).clean == oldPassword)
        #expect(scrub("moonbeam", app: Self.terminal, preceding: ["passwd", oldPassword, oldPassword, oldPassword]).clean == "moonbeam")
    }

    // MARK: - Helpers

    private func scrub(_ text: String, app: String = Self.slack, preceding: [String] = []) -> WritingSecretScrubber.Result {
        WritingSecretScrubber.scrub(text, appBundleIdentifier: app, precedingLines: preceding)
    }

    private func tok(_ kind: Kind) -> String { "\u{27E8}redacted:\(kind.rawValue)\u{27E9}" }

    struct StructuredCase: Sendable, CustomTestStringConvertible {
        let name: String
        let value: String
        let kind: Kind
        init(_ name: String, _ value: String, _ kind: Kind) {
            self.name = name
            self.value = value
            self.kind = kind
        }
        var testDescription: String { name }
    }

    struct Input: Sendable, CustomTestStringConvertible {
        let name: String
        let text: String
        let app: String
        let preceding: [String]
        init(_ name: String, _ text: String, app: String, preceding: [String] = []) {
            self.name = name
            self.text = text
            self.app = app
            self.preceding = preceding
        }
        var testDescription: String { name }
    }
}
