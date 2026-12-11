import Foundation
import Testing
@testable import TranscriptedWritingCore
@testable import TranscriptedWritingRuntime

@Suite("Closed writing has a durable owner")
struct WritingDurabilityTests {
    private static let start: Int64 = 1_790_350_931_387

    @Test("More than 32 closed entries survive a blocked library and a fresh recorder")
    func outageAndRestart() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try Data().write(to: fixture.writing)
        var recorder: WritingDayFileRecorder? = fixture.recorder()
        var last: PersonalHistoryEvent!
        for index in 0..<40 {
            last = Self.event(index)
            #expect(await recorder!.ingest([last]))
            #expect(recorder!.flush())
        }
        #expect(recorder!.lastWriteFailure?.error == .folderUnavailable)
        #expect(try WritingPendingEntryStore.load(in: fixture.pending).entries.count == 40)
        recorder = nil // No flush on destruction: recovery reads only durable state.
        try FileManager.default.removeItem(at: fixture.writing)
        let restarted = fixture.recorder()
        #expect(restarted.flush())
        #expect(restarted.lastWriteFailure == nil)
        #expect(try WritingPendingEntryStore.load(in: fixture.pending).entries.isEmpty)
        #expect(await restarted.ingest([last])) // Lost ACK / resend after restart.
        #expect(restarted.flush())
        let text = try fixture.savedText()
        #expect(text.components(separatedBy: "\nEntry ID:").count - 1 == 40)
        for index in 0..<40 { #expect(text.contains("ordinary writing number \(index)")) }
    }

    @Test("Consent, scope, opt-out and Delete all cannot replay private pending writing")
    func privacyErase() async throws {
        for change in 0..<4 {
            let fixture = try Fixture()
            defer { fixture.remove() }
            try Data().write(to: fixture.writing)
            let recorder = fixture.recorder()
            #expect(await recorder.ingest([Self.event(0)]))
            #expect(recorder.flush())
            switch change {
            case 0: fixture.gate.value.consentIdentifier = "new-consent"
            case 1: fixture.gate.value.appScope = .picked(["com.example.other"])
            case 2: fixture.gate.value.enabled = false
            default:
                // The library is unavailable, so Delete all reports incomplete,
                // but still erases its separately reachable pending ownership.
                #expect(!recorder.deleteAll())
            }
            if change != 3 { #expect(recorder.reconcilePrivacy()) }
            try FileManager.default.removeItem(at: fixture.writing)
            #expect(fixture.recorder().flush())
            #expect(try fixture.savedText().isEmpty)
        }
    }

    @Test("Open raw text never reaches the journal; closed entries are scrubbed and owner-only")
    func privateScrubbedJournal() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try Data().write(to: fixture.writing)
        let recorder = fixture.recorder()
        #expect(await recorder.ingest([Self.event(0, text: "the wifi password is sunshine")]))
        #expect(!FileManager.default.fileExists(atPath: fixture.pending.appendingPathComponent(WritingPendingEntryStore.fileName).path))
        #expect(recorder.flush())
        let file = fixture.pending.appendingPathComponent(WritingPendingEntryStore.fileName)
        let json = try String(contentsOf: file, encoding: .utf8)
        #expect(!json.contains("sunshine"))
        #expect(json.contains("redacted"))
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let folder = try FileManager.default.attributesOfItem(atPath: fixture.pending.path)
        #expect((folder[.posixPermissions] as? NSNumber)?.intValue == 0o700)
    }

    private static func event(_ index: Int, text: String? = nil) -> PersonalHistoryEvent {
        PersonalHistoryEvent(id: "event-\(index)", timestampMilliseconds: start + Int64(index) * 3_000,
            historyIdentifier: "history", consentIdentifier: "consent", sessionIdentifier: "segment-\(index)",
            appBundleIdentifier: "com.example.editor", source: .typed, text: text ?? "ordinary writing number \(index)")!
    }

    private struct Fixture {
        let root: URL
        let gate = GateBox()
        var writing: URL { root.appendingPathComponent("writing") }
        var pending: URL { root.appendingPathComponent("pending") }
        init() throws {
            root = WritingDayFileStore.resolved(FileManager.default.temporaryDirectory)
                .appendingPathComponent("writing-durability-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
        func recorder() -> WritingDayFileRecorder {
            let writing = writing, pending = pending, gate = gate
            return WritingDayFileRecorder(directory: { writing }, pendingDirectory: { pending },
                savePending: { try WritingPendingEntryStore.save($0, in: $1) }, gate: { gate.value },
                appName: { _ in "Editor" }, now: { Date(timeIntervalSince1970: Double(WritingDurabilityTests.start) / 1_000) },
                timeZone: { TimeZone(identifier: "America/Chicago")! }, entryIDSuffix: { "0000abcd" })
        }
        func savedText() throws -> String {
            try WritingDayFileStore.dayFileNames(in: writing).map {
                String(decoding: try WritingDayFileStore.contents(ofDayFile: $0, in: writing) ?? Data(), as: UTF8.self)
            }.joined(separator: "\n")
        }
    }

    private final class GateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = WritingDayFileRecorder.Gate(enabled: true, historyIdentifier: "history", consentIdentifier: "consent")
        var value: WritingDayFileRecorder.Gate {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }
}
