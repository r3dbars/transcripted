// TestHelpers.swift
// Minimal assertion helpers for test suite (no XCTest dependency)

import Foundation

private let testStateLock = NSLock()
private var storedTotalTests = 0
private var storedPassedTests = 0
private var storedFailedTests = 0
private var storedCurrentSuiteName = ""
private var storedQuarantinedSuiteCount = 0
private var recordedFailureLines: [String] = []

var totalTests: Int {
    get { testStateLock.withLock { storedTotalTests } }
    set { testStateLock.withLock { storedTotalTests = newValue } }
}

var passedTests: Int {
    get { testStateLock.withLock { storedPassedTests } }
    set { testStateLock.withLock { storedPassedTests = newValue } }
}

var failedTests: Int {
    get { testStateLock.withLock { storedFailedTests } }
    set { testStateLock.withLock { storedFailedTests = newValue } }
}

/// Every FAIL line, in order. The runner repeats them under its summary, so a
/// summary always names the tests behind its count. If two runs ever write to
/// one log, each summary still says what failed.
var failureLines: [String] {
    testStateLock.withLock { recordedFailureLines }
}

/// The suite runSuite is running now, so a recapped FAIL line says which test
/// it came from.
var currentSuiteName: String {
    get { testStateLock.withLock { storedCurrentSuiteName } }
    set { testStateLock.withLock { storedCurrentSuiteName = newValue } }
}

func recordAssertionResult(passed: Bool, failureLine: () -> String) {
    if passed {
        testStateLock.withLock {
            storedTotalTests += 1
            storedPassedTests += 1
        }
    } else {
        let line = failureLine()
        testStateLock.withLock {
            storedTotalTests += 1
            storedFailedTests += 1
            recordedFailureLines.append(storedCurrentSuiteName.isEmpty ? line : "\(line)  (in \(storedCurrentSuiteName))")
        }
        print(line)
    }
}

struct ObservabilitySanitizerCorpus: Decodable {
    let cases: [ObservabilitySanitizerCorpusCase]
}

struct ObservabilitySanitizerCorpusCase: Decodable {
    let id: String
    let input: String
    let mustNotContain: [String]
    let mustContain: [String]

    enum CodingKeys: String, CodingKey {
        case id
        case input
        case mustNotContain = "must_not_contain"
        case mustContain = "must_contain"
    }
}

func assertEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String = "", file: String = #file, line: Int = #line) {
    recordAssertionResult(passed: actual == expected) {
        let loc = "\(URL(fileURLWithPath: file).lastPathComponent):\(line)"
        return "  FAIL [\(loc)] \(message.isEmpty ? "" : message + " — ")expected \(expected), got \(actual)"
    }
}

func assertTrue(_ condition: Bool, _ message: String = "", file: String = #file, line: Int = #line) {
    recordAssertionResult(passed: condition) {
        let loc = "\(URL(fileURLWithPath: file).lastPathComponent):\(line)"
        return "  FAIL [\(loc)] \(message.isEmpty ? "expected true" : message)"
    }
}

func assertFalse(_ condition: Bool, _ message: String = "", file: String = #file, line: Int = #line) {
    assertTrue(!condition, message.isEmpty ? "expected false" : message, file: file, line: line)
}

func assertNil<T>(_ value: T?, _ message: String = "", file: String = #file, line: Int = #line) {
    recordAssertionResult(passed: value == nil) {
        let loc = "\(URL(fileURLWithPath: file).lastPathComponent):\(line)"
        return "  FAIL [\(loc)] \(message.isEmpty ? "expected nil" : message), got \(String(describing: value))"
    }
}

func assertNotNil<T>(_ value: T?, _ message: String = "", file: String = #file, line: Int = #line) {
    recordAssertionResult(passed: value != nil) {
        let loc = "\(URL(fileURLWithPath: file).lastPathComponent):\(line)"
        return "  FAIL [\(loc)] \(message.isEmpty ? "expected non-nil" : message)"
    }
}

/// Suites benched in an optional Tests/quarantine.txt, one per line as
/// `YYYY-MM-DD | <runSuite name> | <why, and who fixes it>`. A benched suite is
/// skipped and reported instead of turning unrelated PRs red while it gets
/// fixed.
let quarantinedSuites: [String: String] = {
    guard let text = try? String(contentsOf: repoFixtureURL("Tests/quarantine.txt"), encoding: .utf8) else {
        return [:]
    }
    var suites: [String: String] = [:]
    for rawLine in text.split(separator: "\n") {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line.hasPrefix("#") { continue }
        let parts = line.split(separator: "|", maxSplits: 2).map { $0.trimmingCharacters(in: .whitespaces) }
        if parts.count == 3 { suites[parts[1]] = parts[2] }
    }
    return suites
}()

var quarantinedSuiteCount: Int {
    get { testStateLock.withLock { storedQuarantinedSuiteCount } }
    set { testStateLock.withLock { storedQuarantinedSuiteCount = newValue } }
}

private func skipQuarantinedSuite(_ name: String) -> Bool {
    guard let reason = quarantinedSuites[name] else { return false }
    testStateLock.withLock { storedQuarantinedSuiteCount += 1 }
    print("Skipping \(name) (quarantined: \(reason))")
    return true
}

func runSuite(_ name: String, _ block: () -> Void) {
    if skipQuarantinedSuite(name) { return }
    currentSuiteName = name
    print("Running \(name)...")
    block()
}

func runSuite(_ name: String, _ block: () async -> Void) async {
    if skipQuarantinedSuite(name) { return }
    currentSuiteName = name
    print("Running \(name)...")
    await block()
}

func repoFixtureURL(_ relativePath: String) -> URL {
    URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        .appendingPathComponent(relativePath)
}

func loadJSONFixture<T: Decodable>(_ relativePath: String, as type: T.Type = T.self, file: String = #file, line: Int = #line) -> T {
    let url = repoFixtureURL(relativePath)

    do {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(T.self, from: data)
    } catch {
        recordAssertionResult(passed: false) {
            let loc = "\(URL(fileURLWithPath: file).lastPathComponent):\(line)"
            return "  FAIL [\(loc)] could not load fixture \(relativePath): \(error)"
        }
        fatalError("Missing required fixture \(relativePath)")
    }
}

/// The app's pending-audio folder, only when it sits inside the test container.
/// An empty or relative `TRANSCRIPTED_CONTAINER_DIR` falls back to the real
/// Application Support folder, so check where the path landed, not the variable.
func isolatedPendingAudioRoot(
    _ pendingRoot: URL = MeetingStoragePaths.pendingAudioRoot,
    container: String? = ProcessInfo.processInfo.environment["TRANSCRIPTED_CONTAINER_DIR"]
) throws -> URL {
    func path(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path }
    let realRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Transcripted", isDirectory: true)
    guard let container, container.hasPrefix("/"),
          path(pendingRoot).hasPrefix(path(URL(fileURLWithPath: container, isDirectory: true)) + "/"),
          !path(pendingRoot).hasPrefix(path(realRoot) + "/") else {
        throw CocoaError(.fileWriteNoPermission)
    }
    return pendingRoot
}
