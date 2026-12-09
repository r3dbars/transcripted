import Foundation
import Security
import Testing
@testable import TranscriptedKeyboard
@testable import TranscriptedWritingRuntime
import TranscriptedWritingCore

@Suite("Writing capture authentication")
struct GhostBrainAuthenticationTests {
    @Test("A trusted process needs the current launch secret to record")
    func requiresCurrentSecret() async throws {
        let service = Self.testService()
        let ingest = RecordingIngest()
        let authorize = try Self.testPeer()
        let first = GhostBrainServerHost(personalHistory: ingest, service: service, authorize: authorize)
        defer { first.stop() }
        try #require(await first.start())
        let opened = try Self.exchange(Data(), id: .open, service: service)
        try #require(authorize(opened.sender))
        let firstSecret = opened.body
        try #require(firstSecret.count == GhostBrainMachTransport.secretByteCount)
        let events = [try Self.event()]
        let payload = try JSONEncoder().encode(GhostBrainRequest(personalHistoryEvents: events))
        var wrongSecret = firstSecret
        wrongSecret[wrongSecret.startIndex] ^= 1

        let missing = try Self.exchange(payload, id: .record, service: service)
        let wrong = try Self.exchange(wrongSecret + payload, id: .record, service: service)
        #expect(GhostBrainResponse.decode(missing.body) == .unavailable)
        #expect(GhostBrainResponse.decode(wrong.body) == .unavailable)
        #expect(await ingest.batches.isEmpty)

        first.stop()
        let next = GhostBrainServerHost(personalHistory: ingest, service: service, authorize: authorize)
        defer { next.stop() }
        try #require(await next.start())
        let stale = try Self.exchange(firstSecret + payload, id: .record, service: service)
        #expect(GhostBrainResponse.decode(stale.body) == .unavailable)
        #expect(await ingest.batches.isEmpty)

        let response = await GhostBrainClient.recordPersonalHistory(events, service: service, authorize: authorize)
        #expect(response == .recorded)
        #expect(await ingest.batches == [events])
    }

    @Test("An untrusted client cannot get the launch secret")
    func refusesUntrustedClient() async throws {
        let service = Self.testService()
        let ingest = RecordingIngest()
        let server = GhostBrainServerHost(personalHistory: ingest, service: service) { sender in
            GhostBrainMachTransport.PeerIdentity(requirement: "identifier \"com.example.wrong-peer\"")?.matches(sender) == true
        }
        defer { server.stop() }
        try #require(await server.start())

        let response = await GhostBrainClient.recordPersonalHistory([try Self.event()], service: service, authorize: { _ in true })
        #expect(response == .unavailable || response == .timeout)
        #expect(await ingest.batches.isEmpty)
    }

    @Test("The keyboard withholds typing from an untrusted service")
    func refusesUntrustedServer() async throws {
        let service = Self.testService()
        let ingest = RecordingIngest()
        let server = GhostBrainServerHost(personalHistory: ingest, service: service, authorize: try Self.testPeer())
        defer { server.stop() }
        try #require(await server.start())

        let response = await GhostBrainClient.recordPersonalHistory([try Self.event()], service: service) { sender in
            GhostBrainMachTransport.PeerIdentity(requirement: "identifier \"com.example.wrong-peer\"")?.matches(sender) == true
        }
        #expect(response == .unavailable)
        #expect(await ingest.batches.isEmpty)
    }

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
        return { sender in GhostBrainMachTransport.PeerIdentity(requirement: designated)?.matches(sender) == true }
    }

    private static func exchange(
        _ body: Data, id: GhostBrainMachTransport.MessageID, service: String
    ) throws -> GhostBrainMachTransport.Message {
        let port = try #require(GhostBrainMachTransport.connect(service: service))
        defer { GhostBrainMachTransport.releaseSend(port) }
        return try #require(GhostBrainMachTransport.exchange(body, id: id, with: port, deadline: .now() + .seconds(2)))
    }

    private static func event() throws -> PersonalHistoryEvent {
        try #require(PersonalHistoryEvent(
            id: "event", timestampMilliseconds: 1, historyIdentifier: "history",
            sessionIdentifier: "segment", appBundleIdentifier: "com.example.editor",
            source: .typed, text: "A synthetic writing entry"
        ))
    }

    private actor RecordingIngest: PersonalHistoryIngesting {
        private(set) var batches: [[PersonalHistoryEvent]] = []

        func ingest(_ events: [PersonalHistoryEvent]) -> Bool {
            batches.append(events)
            return true
        }
    }
}
