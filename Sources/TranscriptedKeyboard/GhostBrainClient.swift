#if canImport(TranscriptedWritingCore)
import TranscriptedWritingCore
#endif
import Foundation

/// Sends typing only after authenticating the app's response to the handshake.
enum GhostBrainClient {
    private static let timeout: DispatchTimeInterval = .seconds(2)
    private static let worker = DispatchQueue(
        label: "com.justinbetker.draft.ghost-client",
        qos: .userInitiated,
        attributes: .concurrent
    )

    static func encodePersonalHistoryBatch(_ events: [PersonalHistoryEvent]) -> Data? {
        encoded(events)
    }

    static func sendEncodedPersonalHistory(_ payload: Data) async -> GhostBrainResponse {
        let delivery = Delivery()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                worker.async {
                    let response = delivery.send(payload)
                    continuation.resume(returning: response)
                }
            }
        } onCancel: {
            delivery.cancel()
        }
    }

    private static func encoded(_ events: [PersonalHistoryEvent]) -> Data? {
        guard PersonalHistoryEvent.validBatch(events),
              let payload = try? JSONEncoder().encode(GhostBrainRequest(personalHistoryEvents: events)),
              payload.count < GhostBrainRequest.maximumWireBytes else { return nil }
        return payload
    }

    private static func authorizeApp(_ sender: Data) -> Bool {
        return appIdentity?.matches(sender) == true
    }

    private static let appIdentity = GhostBrainMachTransport.PeerIdentity(
        signingIdentifier: TildeProductProfile.current.appBundleIdentifier
    )

    private final class Delivery: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        func cancel() {
            lock.withLock { cancelled = true }
        }

        func send(_ payload: Data) -> GhostBrainResponse {
            guard !lock.withLock({ cancelled }),
                  let port = GhostBrainMachTransport.connect(service: GhostBrainMachTransport.service)
            else { return .unavailable }
            defer { GhostBrainMachTransport.releaseSend(port) }

            let deadline = DispatchTime.now() + GhostBrainClient.timeout
            guard let opened = GhostBrainMachTransport.exchange(Data(), id: .open, with: port, deadline: deadline)
            else { return .unavailable }
            guard GhostBrainClient.authorizeApp(opened.sender), opened.body.count == GhostBrainMachTransport.secretByteCount,
                  !lock.withLock({ cancelled }), DispatchTime.now() < deadline else { return .unavailable }

            guard let recorded = GhostBrainMachTransport.exchange(
                opened.body + payload, id: .record, with: port, deadline: deadline
            ) else { return DispatchTime.now() >= deadline ? .timeout : .unavailable }
            guard GhostBrainClient.authorizeApp(recorded.sender) else { return .unavailable }
            return GhostBrainResponse.decode(recorded.body)
        }
    }
}
