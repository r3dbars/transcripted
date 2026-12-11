import Foundation
import Security
import Testing
@testable import TranscriptedKeyboard
@testable import TranscriptedWritingRuntime
import TranscriptedWritingCore

@Suite("Writing capture authentication", .serialized)
struct GhostBrainAuthenticationTests {
    private static let exchangeTimeout: DispatchTimeInterval = .seconds(15)
    private static let timestamp: Int64 = 1_790_350_931_387

    @Test("A trusted process needs the current launch secret to record")
    func requiresCurrentSecret() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let service = Self.testService()
        let authorize = try Self.testPeer()
        let first = GhostBrainServerHost(personalHistory: fixture.ingest, service: service, authorize: authorize)
        defer { first.stop() }
        try #require(await first.start())

        let opened = try Self.exchange(Data(), id: .open, service: service)
        try #require(authorize(opened.sender))
        let firstSecret = opened.body
        try #require(firstSecret.count == GhostBrainMachTransport.secretByteCount)

        let events = [try Self.event()]
        let payload = try #require(GhostBrainClient.encodePersonalHistoryBatch(events))
        var wrongSecret = firstSecret
        wrongSecret[wrongSecret.startIndex] ^= 1

        let missing = try Self.exchange(payload, id: .record, service: service)
        let wrong = try Self.exchange(wrongSecret + payload, id: .record, service: service)
        #expect(GhostBrainResponse.decode(missing.body) == .unavailable)
        #expect(GhostBrainResponse.decode(wrong.body) == .unavailable)
        #expect(fixture.recorder.flush())
        #expect(try fixture.savedText().isEmpty)

        first.stop()
        let next = GhostBrainServerHost(personalHistory: fixture.ingest, service: service, authorize: authorize)
        defer { next.stop() }
        try #require(await next.start())

        let stale = try Self.exchange(firstSecret + payload, id: .record, service: service)
        #expect(GhostBrainResponse.decode(stale.body) == .unavailable)
        #expect(fixture.recorder.flush())
        #expect(try fixture.savedText().isEmpty)

        let reopened = try Self.exchange(Data(), id: .open, service: service)
        try #require(authorize(reopened.sender))
        let currentSecret = reopened.body
        try #require(currentSecret.count == GhostBrainMachTransport.secretByteCount)
        #expect(currentSecret != firstSecret)

        let recorded = try Self.exchange(currentSecret + payload, id: .record, service: service)
        try #require(authorize(recorded.sender))
        #expect(GhostBrainResponse.decode(recorded.body) == .recorded)
        #expect(fixture.recorder.flush())
        #expect(try fixture.savedText().contains("A synthetic writing entry"))
    }

    @Test("An untrusted client cannot get the launch secret or record")
    func refusesUntrustedClient() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let service = Self.testService()
        let wrongPeer = try #require(GhostBrainMachTransport.PeerIdentity(requirement: "identifier \"com.example.wrong-peer\""))
        let server = GhostBrainServerHost(personalHistory: fixture.ingest, service: service) { sender in
            wrongPeer.matches(sender)
        }
        defer { server.stop() }
        try #require(await server.start())

        let openReply = Self.tryExchange(Data(), id: .open, service: service)
        #expect(openReply == nil)

        let payload = try #require(GhostBrainClient.encodePersonalHistoryBatch([try Self.event()]))
        let fakeSecret = Data(repeating: 0xAA, count: GhostBrainMachTransport.secretByteCount)
        let recordReply = Self.tryExchange(fakeSecret + payload, id: .record, service: service)
        #expect(recordReply == nil)
        #expect(fixture.recorder.flush())
        #expect(try fixture.savedText().isEmpty)
    }

    @Test("Audit-token peer identity rejects wrong signing identifiers and malformed tokens")
    func rejectsUntrustedServerAuditToken() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let service = Self.testService()
        let authorize = try Self.testPeer()
        let server = GhostBrainServerHost(personalHistory: fixture.ingest, service: service, authorize: authorize)
        defer { server.stop() }
        try #require(await server.start())

        let opened = try Self.exchange(Data(), id: .open, service: service)
        let wrongServer = try #require(GhostBrainMachTransport.PeerIdentity(requirement: "identifier \"com.example.wrong-peer\""))
        #expect(authorize(opened.sender))
        #expect(!wrongServer.matches(opened.sender))
        #expect(!authorize(Data()))
        #expect(!authorize(Data(repeating: 0, count: opened.sender.count)))
        #expect(fixture.recorder.flush())
        #expect(try fixture.savedText().isEmpty)
    }

    // MARK: - Helpers

    private static func testService() -> String {
        "com.transcripted.tests.writing." + UUID().uuidString
    }

    private static func testPeer() throws -> @Sendable (Data) -> Bool {
        var own: SecCode?
        var code: SecStaticCode?
        var requirement: SecRequirement?
        var text: CFString?
        try #require(SecCodeCopySelf([], &own) == errSecSuccess)
        try #require(SecCodeCopyStaticCode(try #require(own), [], &code) == errSecSuccess)
        try #require(SecCodeCopyDesignatedRequirement(try #require(code), [], &requirement) == errSecSuccess)
        try #require(SecRequirementCopyString(try #require(requirement), [], &text) == errSecSuccess)
        let designated = try #require(text) as String
        let identity = try #require(GhostBrainMachTransport.PeerIdentity(requirement: designated))
        return { sender in identity.matches(sender) }
    }

    private static func exchange(
        _ body: Data, id: GhostBrainMachTransport.MessageID, service: String
    ) throws -> GhostBrainMachTransport.Message {
        try #require(tryExchange(body, id: id, service: service))
    }

    private static func tryExchange(
        _ body: Data, id: GhostBrainMachTransport.MessageID, service: String
    ) -> GhostBrainMachTransport.Message? {
        guard let port = GhostBrainMachTransport.connect(service: service) else { return nil }
        defer { GhostBrainMachTransport.releaseSend(port) }
        return GhostBrainMachTransport.exchange(body, id: id, with: port, deadline: .now() + exchangeTimeout)
    }

    private static func event() throws -> PersonalHistoryEvent {
        try #require(PersonalHistoryEvent(
            id: "event", timestampMilliseconds: timestamp, historyIdentifier: "history",
            consentIdentifier: "consent", sessionIdentifier: "segment",
            appBundleIdentifier: "com.example.editor", source: .typed, text: "A synthetic writing entry"
        ))
    }

    private struct Fixture {
        let root: URL
        let recorder: WritingDayFileRecorder
        let ingest: WritingHistoryIngest
        var writing: URL { root.appendingPathComponent("writing", isDirectory: true) }

        init() throws {
            let root = WritingDayFileStore.resolved(FileManager.default.temporaryDirectory)
                .appendingPathComponent("writing-auth-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            self.root = root
            let writing = root.appendingPathComponent("writing", isDirectory: true)
            let pending = root.appendingPathComponent("pending", isDirectory: true)
            let recorder = WritingDayFileRecorder(
                directory: { writing },
                pendingDirectory: { pending },
                gate: { .init(enabled: true, historyIdentifier: "history", consentIdentifier: "consent") },
                appName: { _ in "Editor" },
                now: { Date(timeIntervalSince1970: Double(GhostBrainAuthenticationTests.timestamp) / 1_000) },
                timeZone: { TimeZone(identifier: "America/Chicago")! },
                locale: Locale(identifier: "en_US"),
                entryIDSuffix: { "0000abcd" }
            )
            self.recorder = recorder
            self.ingest = WritingHistoryIngest(dayFiles: recorder, appScope: { .all })
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func savedText() throws -> String {
            try WritingDayFileStore.dayFileNames(in: writing).map {
                String(decoding: try WritingDayFileStore.contents(ofDayFile: $0, in: writing) ?? Data(), as: UTF8.self)
            }.joined(separator: "\n")
        }
    }
}
