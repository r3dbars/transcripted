#if TRANSCRIPTEDCLI_WITH_MEETING_IMPORT
import Foundation
import TranscriptedCaptureKit
import TranscriptedCore
import XCTest

final class SpeakerMatchThresholdCommandTests: XCTestCase {
    func testSavedCutoffNamesAnEligibleNearMatchAndResetRestoresTheModelDefault() throws {
        let domain = "test.transcripted.speaker-cutoff.\(UUID())"
        defer { _ = SpeakerAutoNamingPreference.save(nil, in: domain) }

        let profile = SpeakerProfile(
            id: UUID(), displayName: "Fixture Person", nameSource: NameSource.userManual,
            embedding: [1, 0], firstSeen: .distantPast, lastSeen: .distantPast,
            callCount: 5, confidence: 0.9, disputeCount: 0, confirmedMeetingCount: 5
        )
        func matchedName(runnerUp: Double = 0.70) -> String? {
            let thresholds = SpeakerEmbeddingThresholds.reDimNet2B4.applyingAutoNamingCutoff(
                SpeakerAutoNamingPreference.cutoff(in: domain)
            )
            return SpeakerNamingPolicy.initialMapping(
                speakerId: "1", profile: profile, similarity: 0.938,
                secondBestSimilarity: runnerUp, thresholds: thresholds
            ).identifiedName
        }

        XCTAssertNil(matchedName())
        XCTAssertEqual(try cli(["0.935"], domain: domain).status, 0)
        XCTAssertEqual(matchedName(), "Fixture Person")
        XCTAssertNil(matchedName(runnerUp: 0.90))

        for invalid in ["0.90", "1.01", "nan", "inf"] {
            let result = try cli([invalid], domain: domain)
            XCTAssertNotEqual(result.status, 0, invalid)
            XCTAssertTrue(result.output.contains("0.91 to 1.0"), result.output)
            XCTAssertEqual(SpeakerAutoNamingPreference.cutoff(in: domain), 0.935)
        }

        let status = try cli([], domain: domain)
        XCTAssertEqual(status.status, 0)
        XCTAssertTrue(status.output.contains("0.935"), status.output)
        XCTAssertEqual(try cli(["reset"], domain: domain).status, 0)
        XCTAssertNil(SpeakerAutoNamingPreference.cutoff(in: domain))
        XCTAssertNil(matchedName())
    }

    func testHarnessRequiresAnIsolatedDefaultsDomain() throws {
        let result = try cli([], domain: nil)
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("test defaults domain"), result.output)
    }

    private func cli(_ arguments: [String], domain: String?) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
            .appendingPathComponent("transcripted-cli")
        process.arguments = ["speaker-match-threshold"] + arguments
        var environment = ProcessInfo.processInfo.environment
        for key in CustomDictionaryLocation.harnessEnvironmentKeys { environment[key] = nil }
        environment[CustomDictionaryLocation.domainEnvironmentKey] = domain
        environment["TRANSCRIPTED_AUTOMATED_HARNESS"] = "1"
        environment["TRANSCRIPTED_DISABLE_FILE_LOGGER"] = "1"
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output, as: UTF8.self))
    }
}
#endif
