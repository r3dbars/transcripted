import Foundation
import XCTest
@testable import TranscriptedCaptureKit

/// Promises of `CustomDictionaryStore.add`:
/// - every word it reports as added is a rule the app's parser now returns;
/// - it only appends: existing lines, including ones the app wrote with its
///   own bullets and delimiters, stay byte for byte;
/// - another writer that drops the words between write and read-back gets
///   merged again, and words that never stick are an error, not a success;
/// - concurrent tool writers don't lose each other's words.
final class CustomDictionaryStoreTests: XCTestCase {
    final class MemoryStorage: CustomDictionaryStorage, @unchecked Sendable {
        private let lock = NSLock()
        private var raw: String
        /// Runs after each write, standing in for another writer.
        var afterWrite: ((inout String) -> Void)?
        init(_ raw: String = "") { self.raw = raw }
        var lockName: String { "test.memory" }
        var lockDirectory: URL? { nil }
        func readRawText() -> String {
            lock.lock(); defer { lock.unlock() }
            return raw
        }
        func writeRawText(_ rawText: String) {
            lock.lock(); defer { lock.unlock() }
            raw = rawText
            afterWrite?(&raw)
        }
    }

    func testAddedRulesAreWhatTheAppParses() throws {
        let existing = "• Acme\npost  hog => PostHog\nokay ours = OKRs\n"
        let storage = MemoryStorage(existing)
        let report = try CustomDictionaryStore.add(
            [
                CustomDictionaryAddition(term: "Kubernetes"),
                CustomDictionaryAddition(term: "Tilde Line", heard: " tilled line "),
                CustomDictionaryAddition(term: "Grafana", heard: "grafana"),
            ],
            to: storage,
            lockDirectory: nil
        )

        XCTAssertEqual(report.addedCount, 3)
        XCTAssertEqual(storage.readRawText(), existing + "Kubernetes\ntilled line -> Tilde Line\nGrafana")
        let parsed = CustomDictionaryFormat.entries(from: storage.readRawText())
        XCTAssertTrue(parsed.contains(CustomDictionaryEntry(spoken: "tilled line", replacement: "Tilde Line")))
        XCTAssertTrue(parsed.contains(CustomDictionaryEntry(spoken: "Grafana", replacement: "Grafana")), "same words in other capitals save as the bare term")
        XCTAssertEqual(report.entryCount, parsed.count)
    }

    func testRulesAlreadyThereMatchWhateverDelimiterOrCaseTheyUse() throws {
        let storage = MemoryStorage("Post Hog => PostHog")
        let report = try CustomDictionaryStore.add([CustomDictionaryAddition(term: "PostHog", heard: "post hog")], to: storage, lockDirectory: nil)
        XCTAssertEqual(report.results.map(\.outcome), [.alreadyPresent])
        XCTAssertEqual(storage.readRawText(), "Post Hog => PostHog")
    }

    func testADroppedWriteIsMergedAgain() throws {
        let storage = MemoryStorage("Acme")
        var drops = 1
        storage.afterWrite = { raw in
            guard drops > 0 else { return }
            drops -= 1
            raw = "Acme\nGrafana" // the Settings editor saved its own copy over ours
        }
        let report = try CustomDictionaryStore.add([CustomDictionaryAddition(term: "Kubernetes")], to: storage, lockDirectory: nil)
        XCTAssertEqual(report.addedCount, 1)
        XCTAssertEqual(storage.readRawText(), "Acme\nGrafana\nKubernetes", "the other writer's word survives too")
    }

    func testWordsThatNeverStickAreAnError() {
        let storage = MemoryStorage("Acme")
        storage.afterWrite = { raw in raw = "Acme" }
        XCTAssertThrowsError(try CustomDictionaryStore.add([CustomDictionaryAddition(term: "Kubernetes")], to: storage, lockDirectory: nil)) { error in
            XCTAssertTrue(error is CustomDictionaryWriteError, "\(error)")
        }
    }

    func testTextNearTheLengthCapIsRefused() {
        let long = (1...150).map { "Word\($0)\(String(repeating: "x", count: 70))" }.joined(separator: "\n")
        XCTAssertGreaterThan(long.count, 11_000)
        let storage = MemoryStorage(long)
        let many = (1...20).map { CustomDictionaryAddition(term: "Term\($0)\(String(repeating: "y", count: 50))") }
        XCTAssertThrowsError(try CustomDictionaryStore.add(many, to: storage, lockDirectory: nil)) { error in
            XCTAssertTrue((error as? CustomDictionaryInputError)?.message.contains("character limit") == true, "\(error)")
        }
        XCTAssertEqual(storage.readRawText(), long)
    }

    func testConcurrentToolWritersKeepEveryWord() throws {
        let storage = MemoryStorage()
        let lockDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("dictionary-lock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: lockDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: lockDirectory) }

        // Without the lock these read-modify-write cycles interleave.
        let slow = SlowStorage(storage)
        DispatchQueue.concurrentPerform(iterations: 8) { worker in
            _ = try? CustomDictionaryStore.add([CustomDictionaryAddition(term: "Term\(worker)")], to: slow, lockDirectory: lockDirectory)
        }
        let parsed = Set(CustomDictionaryFormat.entries(from: storage.readRawText()).map(\.replacement))
        XCTAssertEqual(parsed, Set((0..<8).map { "Term\($0)" }))
    }

    func testARealDefaultsDomainIsReadableByAnotherProcess() throws {
        let domain = "test.transcripted.kit-dictionary.\(UUID().uuidString.prefix(8).lowercased())"
        let storage = try XCTUnwrap(AppDefaultsDictionaryStorage(domain: domain))
        defer { UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain) }

        _ = try CustomDictionaryStore.add([CustomDictionaryAddition(term: "PostHog", heard: "post hog")], to: storage, lockDirectory: nil)

        let reader = Process()
        let output = Pipe()
        reader.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        reader.arguments = ["read", domain, CustomDictionaryFormat.preferenceKey]
        reader.standardOutput = output
        reader.standardError = Pipe()
        try reader.run()
        reader.waitUntilExit()
        let stored = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(stored.trimmingCharacters(in: .whitespacesAndNewlines), "post hog -> PostHog")
    }

    func testOnlyPlainDomainsAreAccepted() {
        XCTAssertNil(AppDefaultsDictionaryStorage(domain: "../x"))
        XCTAssertNil(AppDefaultsDictionaryStorage(domain: "nodots"))
        XCTAssertNil(AppDefaultsDictionaryStorage(domain: "a/b.c"))
        XCTAssertNotNil(AppDefaultsDictionaryStorage(domain: "test.transcripted.ok-1"))
    }

    /// Yields between read and write so unlocked writers would race.
    private final class SlowStorage: CustomDictionaryStorage, @unchecked Sendable {
        let inner: MemoryStorage
        init(_ inner: MemoryStorage) { self.inner = inner }
        var lockName: String { "test.slow.\(ObjectIdentifier(inner).hashValue)" }
        var lockDirectory: URL? { nil }
        func readRawText() -> String {
            let raw = inner.readRawText()
            usleep(2_000)
            return raw
        }
        func writeRawText(_ rawText: String) { inner.writeRawText(rawText) }
    }
}
