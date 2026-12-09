import Foundation
import XCTest
@testable import TranscriptedCaptureKit
@testable import transcripted_cli

/// Promises of `add-dictionary-words`:
/// - "heard -> Term" and bare terms become additions, and the output says
///   what happened to each word without echoing an existing fix;
/// - writers in separate processes never lose each other's words, whichever
///   writes first, including a writer that still has the old value cached;
/// - a harness run can't write the app's real dictionary.
final class DictionaryCommandTests: XCTestCase {
    func testArgumentsBecomeAdditions() {
        XCTAssertEqual(
            DictionaryCommandInput.additions(from: ["Kubernetes", "post hog -> PostHog"]),
            [
                CustomDictionaryAddition(term: "Kubernetes"),
                CustomDictionaryAddition(term: " PostHog", heard: "post hog "),
            ]
        )
    }

    func testTextOutputNamesEachOutcome() {
        let report = CustomDictionaryAddReport(
            results: [
                CustomDictionaryAddResult(term: "Kubernetes", heard: nil, outcome: .added),
                CustomDictionaryAddResult(term: "PostHog", heard: "post hog", outcome: .alreadyPresent),
                CustomDictionaryAddResult(term: "Grafana", heard: "graph ana", outcome: .conflict),
            ],
            entryCount: 7,
            maxEntries: 200
        )
        XCTAssertEqual(DictionaryCommandOutput.text(report), """
        added: Kubernetes
        already there: post hog -> PostHog
        left alone: graph ana already has a different fix (see Corrections in Settings › Advanced)
        Dictionary: 7 of 200 rules.
        """)
    }

    // MARK: Separate processes

    private var domain: String!
    private var support: URL!

    override func setUp() {
        domain = "test.transcripted.cli-dictionary.\(UUID().uuidString.prefix(8).lowercased())"
        support = FileManager.default.temporaryDirectory.appendingPathComponent("cli-dictionary-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain)
        try? FileManager.default.removeItem(at: support)
    }

    private var executable: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".build/debug/transcripted-cli")
    }

    private func cli(_ words: [String], extra: [String: String] = [:]) throws -> Process {
        let process = Process()
        process.executableURL = executable
        process.arguments = ["add-dictionary-words"] + words
        var environment = ProcessInfo.processInfo.environment
        for key in CustomDictionaryLocation.harnessEnvironmentKeys { environment[key] = nil }
        environment["TRANSCRIPTED_APP_DEFAULTS_DOMAIN"] = domain
        environment["TRANSCRIPTED_SUPPORT_ROOT"] = support.path
        environment["TRANSCRIPTED_DISABLE_FILE_LOGGER"] = "1"
        for (key, value) in extra { environment[key] = value }
        process.environment = environment
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        return process
    }

    private func savedRules() -> Set<String> {
        CFPreferencesAppSynchronize(domain as CFString)
        let raw = UserDefaults(suiteName: domain)?.string(forKey: CustomDictionaryFormat.preferenceKey) ?? ""
        return Set(CustomDictionaryFormat.entries(from: raw).map(\.replacement))
    }

    func testConcurrentProcessesKeepEveryWord() throws {
        let processes = try (0..<8).map { try cli(["Term\($0)"]) }
        processes.forEach { $0.waitUntilExit() }
        XCTAssertEqual(processes.map(\.terminationStatus), Array(repeating: 0, count: 8))
        XCTAssertEqual(savedRules(), Set((0..<8).map { "Term\($0)" }))
    }

    func testAWriterWithTheOldValueCachedKeepsTheOtherProcessesWord() throws {
        // This process plays the app: it has read (and cached) the dictionary.
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defaults.set("Acme", forKey: CustomDictionaryFormat.preferenceKey)
        CFPreferencesAppSynchronize(domain as CFString)
        XCTAssertEqual(defaults.string(forKey: CustomDictionaryFormat.preferenceKey), "Acme")

        // Order 1: the other process writes first, then this one.
        let first = try cli(["Kubernetes"])
        first.waitUntilExit()
        XCTAssertEqual(first.terminationStatus, 0)
        try CustomDictionaryTransaction.run(
            defaults: defaults,
            domain: domain,
            lockURL: support.appendingPathComponent(CustomDictionaryLockFile.name)
        ) { current in current + "\nGrafana" }
        XCTAssertEqual(savedRules(), ["Acme", "Kubernetes", "Grafana"])

        // Order 2: this process writes first, then the other one.
        try CustomDictionaryTransaction.run(
            defaults: defaults,
            domain: domain,
            lockURL: support.appendingPathComponent(CustomDictionaryLockFile.name)
        ) { current in current + "\nPostHog" }
        let second = try cli(["Tilde Line"])
        second.waitUntilExit()
        XCTAssertEqual(second.terminationStatus, 0)
        XCTAssertEqual(savedRules(), ["Acme", "Kubernetes", "Grafana", "PostHog", "Tilde Line"])
    }

    func testAHarnessRunCantWriteTheRealDictionary() throws {
        let process = Process()
        process.executableURL = executable
        process.arguments = ["add-dictionary-words", "Kubernetes"]
        var environment = ProcessInfo.processInfo.environment
        environment["TRANSCRIPTED_APP_DEFAULTS_DOMAIN"] = CustomDictionaryLocation.appDomain
        environment["TRANSCRIPTED_AUTOMATED_HARNESS"] = "1"
        environment["TRANSCRIPTED_DISABLE_FILE_LOGGER"] = "1"
        process.environment = environment
        let errors = Pipe()
        process.standardOutput = Pipe()
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        XCTAssertNotEqual(process.terminationStatus, 0)
        let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertTrue(message.contains("test defaults domain"), message)
    }
}
