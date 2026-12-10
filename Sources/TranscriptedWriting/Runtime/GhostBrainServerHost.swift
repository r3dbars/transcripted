#if canImport(TranscriptedWritingCore)
import TranscriptedWritingCore
#endif
import Foundation
import Security

/// Receives local capture batches from the signed writing keyboard.
final class GhostBrainServerHost: @unchecked Sendable {
    private static let lifecycleQueue = DispatchQueue(label: "com.justinbetker.draft.writing-ipc")
    private static let authQueue = DispatchQueue(
        label: "com.justinbetker.draft.writing-auth",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private static let connectionSlots = DispatchSemaphore(value: 4)
    private static let retiringPorts = DispatchGroup()

    private let personalHistory: any PersonalHistoryIngesting
    private let service: String
    private let authorize: @Sendable (Data) -> Bool
    private var source: DispatchSourceMachReceive?
    private var stopped = false
    private var session: Session?

    init(
        personalHistory: any PersonalHistoryIngesting,
        service: String = GhostBrainMachTransport.service,
        authorize: @escaping @Sendable (Data) -> Bool = { GhostBrainServerHost.authorizeKeyboard($0) }
    ) {
        self.personalHistory = personalHistory
        self.service = service
        self.authorize = authorize
    }

    func start() async -> Bool {
        await withCheckedContinuation { continuation in
            Self.lifecycleQueue.async {
                // A fast disable/enable must wait until launchd can give the
                // new listener a receive right for the same service name.
                Self.retiringPorts.notify(queue: Self.lifecycleQueue) {
                    continuation.resume(returning: self.startListening())
                }
            }
        }
    }

    func stop() {
        Self.lifecycleQueue.async {
            self.stopped = true
            self.session?.invalidate()
            self.session = nil
            if let source = self.source {
                Self.retiringPorts.enter()
                source.cancel()
            }
            self.source = nil
        }
    }

    static func personalHistoryResponse(
        _ events: [PersonalHistoryEvent],
        ingest: any PersonalHistoryIngesting
    ) async -> GhostBrainResponse {
        await ingest.recordingResponse(events)
    }

    private func startListening() -> Bool {
        guard !stopped, source == nil else { return false }
        var secret = Data(count: GhostBrainMachTransport.secretByteCount)
        let generated = secret.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            SecRandomCopyBytes(kSecRandomDefault, bytes.count, bytes.baseAddress!)
        }
        guard generated == errSecSuccess,
              let port = GhostBrainMachTransport.listen(service: service) else { return false }
        let session = Session(secret: secret, ingest: personalHistory, authorize: authorize)
        let source = DispatchSource.makeMachReceiveSource(port: port, queue: Self.lifecycleQueue)
        let slots = Self.connectionSlots
        source.setEventHandler {
            guard let message = GhostBrainMachTransport.receiveRequest(on: port) else { return }
            guard slots.wait(timeout: .now()) == .success else { return }
            Self.authQueue.async {
                guard session.authorizeIfActive(message) else {
                    slots.signal()
                    return
                }
                Task.detached(priority: .userInitiated) {
                    defer { slots.signal() }
                    await session.handleAuthorized(message)
                }
            }
        }
        source.setCancelHandler {
            GhostBrainMachTransport.releaseReceive(port)
            if !session.isActive { Self.retiringPorts.leave() }
        }
        self.session = session
        self.source = source
        source.resume()
        return true
    }

    private static func authorizeKeyboard(_ sender: Data) -> Bool {
#if DEBUG
        if ProcessInfo.processInfo.environment["TRANSCRIPTED_WRITING_ALLOW_UNSIGNED_LOCAL_PEER"] == "1" {
            return true
        }
#endif
        return keyboardIdentity?.matches(sender) == true
    }

    private static let keyboardIdentity = GhostBrainMachTransport.PeerIdentity(
        signingIdentifier: TildeProductProfile.current.inputMethodBundleIdentifier
    )

    private final class Session: @unchecked Sendable {
        private let secret: Data
        private let ingest: any PersonalHistoryIngesting
        private let authorize: @Sendable (Data) -> Bool
        private let state = NSLock()
        private var active = true

        init(secret: Data, ingest: any PersonalHistoryIngesting, authorize: @escaping @Sendable (Data) -> Bool) {
            self.secret = secret
            self.ingest = ingest
            self.authorize = authorize
        }

        func invalidate() {
            state.withLock { active = false }
        }

        var isActive: Bool { state.withLock { active } }

        func authorizeIfActive(_ message: GhostBrainMachTransport.Message) -> Bool {
            message.reply != nil && authorize(message.sender) && isActive
        }

        func handleAuthorized(_ message: GhostBrainMachTransport.Message) async {
            guard let reply = message.reply, isActive else { return }
            switch message.id {
            case .open:
                if message.body.isEmpty { reply.send(secret) }
            case .record:
                let response = await record(message.body)
                if let body = try? JSONEncoder().encode(response) { reply.send(body) }
            case .reply:
                return
            }
        }

        private func record(_ body: Data) async -> GhostBrainResponse {
            guard body.count >= secret.count,
                  body.withUnsafeBytes({ candidate in
                      secret.withUnsafeBytes { expected in
                          timingsafe_bcmp(candidate.baseAddress!, expected.baseAddress!, secret.count) == 0
                      }
                  }) else { return .unavailable }

            let data = body.dropFirst(secret.count)
            guard data.count < GhostBrainRequest.maximumWireBytes else { return .invalidRequest }
            guard let request = try? JSONDecoder().decode(GhostBrainRequest.self, from: data),
                  request.v == GhostBrainRequest.version else {
                if let rejected = GhostBrainRequest.unsupportedPersonalHistoryEventIDs(in: data) {
                    DiagnosticsLog.shared.record("personal-history-unsupported-version", metadata: [:])
                    return .unsupported(rejectedEventIDs: rejected)
                }
                return .invalidRequest
            }
            guard let events = request.personalHistoryEvents, request.context.isEmpty,
                  PersonalHistoryEvent.validBatch(events) else { return .invalidRequest }
            guard isActive else { return .unavailable }
            return await GhostBrainServerHost.personalHistoryResponse(events, ingest: ingest)
        }
    }
}
