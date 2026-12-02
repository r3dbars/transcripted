import Darwin
import Foundation

/// Cheap answer to "can meaning search run": two `lstat`s and, only when a
/// failure was ever remembered, one tiny file read each. Never starts
/// anything.
enum EmbeddingAvailabilityCheck {
    static func evaluate(layout: EmbeddingLayout, store: EmbeddingStateStore, now: Date = Date()) -> EmbeddingAvailability {
        // The program first: without it this copy of the app has not set
        // meaning search up at all, whatever is in the model folder.
        guard let program = EmbeddingFileStamp.of(layout.programURL),
              access(layout.programURL.path, X_OK) == 0 else {
            return .programMissing
        }
        guard let model = EmbeddingFileStamp.of(layout.modelURL), model.size == layout.pin.bytes else {
            return .modelMissing
        }
        if FileManager.default.fileExists(atPath: layout.modelFailureURL.path),
           let failure = store.readModelFailure(), failure.model == model {
            return .unusable(reason: EmbeddingModelFailure.sentence)
        }
        if FileManager.default.fileExists(atPath: layout.failureURL.path),
           let failure = store.readFailure(), failure.blocks(program: program, now: now) {
            return .unusable(reason: failure.sentence)
        }
        return .ready
    }
}

/// The helper's embedder: talks to the one shared `llama-server`, starting
/// it through a supervisor when nobody has.
///
/// Time limits per call: a query waits at most `queryStartWait` for a server
/// that is starting (then throws `stillStarting`; the launch carries on) and
/// `queryRequest` for an answer from one that is up. Document batches wait
/// `clientWait` and `documentsRequest`. A request that times out gets the
/// server checked, and a hung one replaced (`EmbeddingConnector.retireIfUnresponsive`).
final class SharedServerEmbedder: PassageEmbedding, @unchecked Sendable {
    static let productionIdentity = EmbeddingIdentity(model: "embeddinggemma-2-q8_0", promptVersion: 1, dimensions: 768)

    /// Tokenize rounds per long input before the last-resort cut.
    static let fitRounds = 3

    let identity: EmbeddingIdentity
    let layout: EmbeddingLayout
    let timings: EmbeddingTimings
    private let store: EmbeddingStateStore
    private let connector: EmbeddingConnector
    private let session: URLSession

    init(layout: EmbeddingLayout, timings: EmbeddingTimings, launcher: (any EmbeddingSupervisorLaunching)?,
         identity: EmbeddingIdentity = SharedServerEmbedder.productionIdentity) {
        self.identity = identity
        self.layout = layout
        self.timings = timings
        self.store = EmbeddingStateStore(layout: layout)
        self.connector = EmbeddingConnector(layout: layout, timings: timings, launcher: launcher)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.connectionProxyDictionary = [:]
        configuration.httpMaximumConnectionsPerHost = 2
        session = URLSession(configuration: configuration, delegate: EmbeddingNoRedirects(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func availability() -> EmbeddingAvailability {
        EmbeddingAvailabilityCheck.evaluate(layout: layout, store: store)
    }

    func embedQuery(_ text: String) async throws -> [Float] {
        let vectors = try await embed([EmbeddingPrompts.query(text)], kind: .query)
        return vectors[0]
    }

    func embedDocuments(_ documents: [EmbeddingDocument]) async throws -> [[Float]] {
        var vectors: [[Float]] = []
        vectors.reserveCapacity(documents.count)
        var start = 0
        while start < documents.count {
            let end = min(start + EmbeddingLimits.documentsPerCall, documents.count)
            let inputs = documents[start..<end].map(EmbeddingPrompts.document)
            vectors += try await embed(inputs, kind: .documents)
            start = end
        }
        return vectors
    }

    func noteModelWanted() {
        guard (try? store.prepareDirectory()) != nil else { return }
        store.touchWanted()
    }

    func isYieldingToAppLLM() -> Bool {
        store.isAppLLMActive()
    }

    // MARK: - Requests

    private enum Kind {
        case query
        case documents
    }

    private func embed(_ inputs: [EmbeddingPromptInput], kind: Kind) async throws -> [[Float]] {
        let availability = availability()
        guard availability == .ready else { throw EmbeddingClientError.unavailable(availability) }
        let wait = kind == .query ? timings.queryStartWait : timings.clientWait
        let deadline = connector.clock.uptime() + wait
        do {
            return try await embedOnce(inputs, kind: kind, deadline: deadline)
        } catch let error as URLError where Self.isConnectionLoss(error) {
            // The server stopped between the check and the request (idle
            // exit racing a slow call, or it was killed). One fresh try,
            // inside the same deadline.
            return try await embedOnce(inputs, kind: kind, deadline: deadline)
        }
    }

    private func embedOnce(_ inputs: [EmbeddingPromptInput], kind: Kind, deadline: TimeInterval) async throws -> [[Float]] {
        let connection = try await connector.connection(until: deadline)
        let timeout = requestTimeout(kind, deadline: deadline)
        let data: Data
        do {
            data = try await post("v1/embeddings", body: try EmbeddingWire.requestBody(inputs.map(\.full)),
                                  connection: connection, timeout: timeout)
        } catch EmbeddingClientError.requestFailed(let status)
                    where status != 401 && inputs.contains(where: { !EmbeddingWire.surelyFits($0, budget: EmbeddingServerFlags.inputTokenBudget) }) {
            // The server refuses a whole request when one input is longer
            // than a batch. Fit the long ones and send it once more.
            let fitted = try await fitToContext(inputs, connection: connection)
            data = try await post("v1/embeddings", body: try EmbeddingWire.requestBody(fitted.map(\.full)),
                                  connection: connection, timeout: timeout)
        }
        let vectors = try EmbeddingWire.decodeEmbeddings(data, expectedCount: inputs.count, dimensions: identity.dimensions)
        // Only a call that got its vectors counts as use. Queries extend the
        // full idle window; background document passes only refresh `last-used`
        // so they linger briefly instead of pinning the server in RAM.
        store.touchLastUsed()
        if kind == .query {
            store.touchLastQueryUsed()
        }
        return vectors
    }

    /// A query to a server that was already up gets `queryRequest`. One
    /// that waited for a start gets what is left of `queryStartWait` (at
    /// least a second), so a cold call still returns in about that long.
    private func requestTimeout(_ kind: Kind, deadline: TimeInterval) -> TimeInterval {
        switch kind {
        case .documents:
            return timings.documentsRequest
        case .query:
            return min(timings.queryRequest, max(1, deadline - connector.clock.uptime()))
        }
    }

    /// Inputs short enough in bytes stay as they are. Longer ones are
    /// counted with the server's own tokenizer and shortened until they fit
    /// a batch, so one long passage cannot make a whole batch fail. At most
    /// `fitRounds` counts per input; the last round cuts by bytes so it
    /// surely fits (dropping the title when the prompt alone is too long).
    private func fitToContext(_ inputs: [EmbeddingPromptInput], connection: EmbeddingConnection) async throws
        -> [EmbeddingPromptInput] {
        let budget = EmbeddingServerFlags.inputTokenBudget
        var fitted: [EmbeddingPromptInput] = []
        fitted.reserveCapacity(inputs.count)
        for input in inputs {
            var current = input
            for round in 0..<Self.fitRounds {
                if EmbeddingWire.surelyFits(current, budget: budget) { break }
                let data = try await post(
                    "tokenize", body: try EmbeddingWire.tokenizeBody(current.full),
                    connection: connection, timeout: timings.queryRequest
                )
                let tokens = try EmbeddingWire.decodeTokenCount(data)
                if tokens <= budget { break }
                let lastRound = round == Self.fitRounds - 1
                current = lastRound || current.text.isEmpty
                    ? EmbeddingWire.cutToSurelyFit(current, budget: budget)
                    : EmbeddingWire.shortened(current, tokens: tokens, budget: budget)
            }
            fitted.append(current)
        }
        return fitted
    }

    private func post(_ path: String, body: Data, connection: EmbeddingConnection, timeout: TimeInterval) async throws
        -> Data {
        guard EmbeddingProcesses.holdsListeningSocket(pid: connection.server.pid, port: connection.port) else {
            throw URLError(.cannotConnectToHost)
        }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(connection.port)/\(path)")!)
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(connection.key)", forHTTPHeaderField: "Authorization")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            await connector.retireIfUnresponsive(connection)
            throw EmbeddingClientError.requestTimedOut
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw EmbeddingClientError.requestFailed(status: status) }
        return data
    }

    private static func isConnectionLoss(_ error: URLError) -> Bool {
        [.cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet].contains(error.code)
    }
}

private final class EmbeddingNoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
