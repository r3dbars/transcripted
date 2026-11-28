import Foundation
import MCP
import XCTest
@testable import transcripted_mcp

/// A small invented library (two meetings, one dictation day, one writing
/// day) in per-kind folders, indexed, with a fixed clock: Saturday
/// 2026-11-28 at 11:00 in Chicago. People are fictional.
final class SurfaceFixture {
    let root: URL
    let meetingsDir: URL
    let dictationsDir: URL
    let writingDir: URL
    let index: TranscriptIndex
    let directories: TranscriptedDataDirectories
    let time: MCPTimeContext

    static let chicago = TimeZone(identifier: "America/Chicago")!
    static let saturdayMorning = ISO8601DateFormatter().date(from: "2026-11-28T17:00:00Z")!

    init() throws {
        root = makeTempDir()
        meetingsDir = root.appendingPathComponent("meetings", isDirectory: true)
        dictationsDir = root.appendingPathComponent("dictations", isDirectory: true)
        writingDir = root.appendingPathComponent("writing", isDirectory: true)
        let indexDir = root.appendingPathComponent("index", isDirectory: true)
        for dir in [meetingsDir, dictationsDir, writingDir, indexDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        try writeFixture(
            makeFixtureJSON(
                title: "Pricing review with Priya",
                date: "2026-11-20T10:00:00-0600",
                speakers: [("mic_0", "You", nil), ("system_0", "Priya Raman", nil)],
                utterances: [
                    ("mic_0", 0.0, 5.0, "Can we settle the pricing tiers today"),
                    ("system_0", 5.0, 10.0, "Yes, the annual plan pricing goes up in January"),
                ]
            ),
            filename: "Call_2026-11-20_10-00-00",
            to: meetingsDir
        )
        try writeFixture(
            makeFixtureJSON(
                title: "Launch plan",
                date: "2026-11-27T18:30:00-0600",
                speakers: [("mic_0", "You", nil), ("system_0", "Marcus Hale", nil)],
                utterances: [
                    ("mic_0", 0.0, 5.0, "Let's walk through the launch checklist"),
                    ("system_0", 5.0, 10.0, "The landing page goes live Monday"),
                ]
            ),
            filename: "Call_2026-11-27_18-30-00",
            to: meetingsDir
        )
        try writeFixture(
            makeDictationDayJSON(
                date: "2026-11-27",
                markdownFilename: "Dictations_2026-11-27.md",
                entries: [
                    ("dictation-20261127-091500-000", "2026-11-27T09:15:00-0600", "Morning note", "Ask Dana about the pricing page copy", "Notes", "pasted"),
                    ("dictation-20261127-182333-000", "2026-11-27T18:23:33-0600", "Evening note", "Book the dentist for next week", "Messages", "pasted"),
                ]
            ),
            filename: "Dictations_2026-11-27",
            to: dictationsDir
        )
        try writeFixture(
            makeWritingDayMarkdown(
                date: "2026-11-26",
                entries: [(
                    "writing-20261126-094211-387-4f2a9c1e", "2026-11-26T15:42:11.387Z",
                    "9:42 AM - Draft the launch email", "Mail", "com.apple.mail",
                    5, 28, 0, "Draft the launch email for Monday"
                )]
            ),
            filename: "Writing_2026-11-26",
            to: writingDir
        )

        index = try TranscriptIndex(indexDir: indexDir)
        try index.reconcile(meetingDirs: [meetingsDir], dictationDirs: [dictationsDir], writingDirs: [writingDir])
        directories = TranscriptedDataDirectories(
            meetingsDir: meetingsDir,
            dictationsDir: dictationsDir,
            writingDir: writingDir,
            indexDir: indexDir
        )
        time = MCPTimeContext(now: Self.saturdayMorning, timeZone: Self.chicago)
    }

    deinit {
        removeTempDir(root)
    }

    func call(_ tool: String, _ arguments: [String: Value] = [:]) -> CallTool.Result {
        dispatchToolCall(
            params: CallTool.Parameters(name: tool, arguments: arguments),
            index: index,
            directories: directories,
            time: time
        )
    }
}

func surfaceText(_ result: CallTool.Result) -> String {
    guard case .text(let text, _, _)? = result.content.first else { return "" }
    return text
}

func surfaceJSON(_ result: CallTool.Result) -> Any? {
    try? JSONSerialization.jsonObject(with: Data(surfaceText(result).utf8))
}

/// Records telemetry instead of sending it.
final class SurfaceTelemetryRecorder: AgentCaptureQueryTelemetryRecording {
    private(set) var observations: [AgentCaptureQueryObservation] = []

    func track(_ observation: AgentCaptureQueryObservation) {
        observations.append(observation)
    }
}

class SurfaceFixtureTestCase: XCTestCase {
    var fixture: SurfaceFixture!
    var telemetry: SurfaceTelemetryRecorder!

    override func setUpWithError() throws {
        try super.setUpWithError()
        telemetry = SurfaceTelemetryRecorder()
        AgentCaptureQueryTelemetryRuntime.recorder = telemetry
        let root = makeTempDir()
        AgentCaptureQueryTelemetryRuntime.buildIdentity = {
            .resolve(environment: [:], bundleInfo: nil, appSupportDirectory: root)
        }
        fixture = try SurfaceFixture()
    }

    override func tearDown() {
        AgentCaptureQueryTelemetryRuntime.recorder = AgentCaptureQueryTelemetry.shared
        AgentCaptureQueryTelemetryRuntime.buildIdentity = { .resolve() }
        fixture = nil
        telemetry = nil
        super.tearDown()
    }

    /// Asserts an input error whose text contains every needle.
    func assertInputError(_ result: CallTool.Result, mentions needles: [String], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(result.isError, true, surfaceText(result), file: file, line: line)
        let text = surfaceText(result)
        for needle in needles {
            XCTAssertTrue(text.contains(needle), "\"\(needle)\" missing from: \(text)", file: file, line: line)
        }
    }
}
