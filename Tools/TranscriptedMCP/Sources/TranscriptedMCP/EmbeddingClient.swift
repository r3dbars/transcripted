import Darwin
import Foundation

/// Cheap answer to "can meaning search run": two `lstat`s and, only when a
/// failure was ever remembered, one tiny file read. Never starts anything.
enum EmbeddingAvailabilityCheck {
    static func evaluate(layout: EmbeddingLayout, store: EmbeddingStateStore) -> EmbeddingAvailability {
        guard let model = EmbeddingFileStamp.of(layout.modelURL), model.size == layout.pin.bytes else {
            return .modelMissing
        }
        guard let program = EmbeddingFileStamp.of(layout.programURL),
              access(layout.programURL.path, X_OK) == 0 else {
            return .programMissing
        }
        if FileManager.default.fileExists(atPath: layout.failureURL.path),
           let failure = store.readFailure(), failure.program == program {
            return .unusable(reason: failure.sentence)
        }
        return .ready
    }
}

/// The helper's embedder: talks to the one shared `llama-server`, starting
/// it through a supervisor when nobody has.
final class SharedServerEmbedder: PassageEmbedding, @unchecked Sendable {
    static let productionIdentity = EmbeddingIdentity(model: "embeddinggemma-2-q8_0", promptVersion: 1, dimensions: 768)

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
        self.connector = EmbeddingConnector(layout: layout, timings: timings, launcher: launcher, identity: identity.key)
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
        let vectors = try await embed([EmbeddingPrompts.query(text)], timeout: timings.queryRequest)
        return vectors[0]
    }

    func embedDocuments(_ documents: [EmbeddingDocument]) async throws -> [[Float]] {
        var vectors: [[Float]] = []
        vectors.reserveCapacity(documents.count)
        var start = 0
        while start < documents.count {
            let end = min(start + EmbeddingLimits.documentsPerCall, documents.count)
            let inputs = documents[start..<end].map(EmbeddingPrompts.document)
            vectors += try await embed(inputs, timeout: timings.documentsRequest)
            start = end
        }
        return vectors
    }

    func noteModelWanted() {
        guard (try? store.prepareDirectory()) != nil else { return }
        store.touchWanted()
    }

    // MARK: - Requests

    private func embed(_ inputs: [EmbeddingPromptInput], timeout: TimeInterval) async throws -> [[Float]] {
        let availability = availability()
        guard availability == .ready else { throw EmbeddingClientError.unavailable(availability) }
        do {
            return try await embedOnce(inputs, timeout: timeout)
        } catch let error as URLError where Self.isConnectionLoss(error) {
            // The server stopped between the check and the request (idle
            // exit racing a slow call, or it was killed). One fresh try.
            return try await embedOnce(inputs, timeout: timeout)
        }
    }

    private func embedOnce(_ inputs: [EmbeddingPromptInput], timeout: TimeInterval) async throws -> [[Float]] {
        let connection = try await connector.connection()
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
        return try EmbeddingWire.decodeEmbeddings(data, expectedCount: inputs.count, dimensions: identity.dimensions)
    }

    /// Inputs short enough in bytes stay as they are. Longer ones are
    /// counted with the server's own tokenizer and shortened until they fit
    /// a batch, so one long passage cannot make a whole batch fail.
    private func fitToContext(_ inputs: [EmbeddingPromptInput], connection: EmbeddingConnection) async throws
        -> [EmbeddingPromptInput] {
        let budget = EmbeddingServerFlags.inputTokenBudget
        var fitted: [EmbeddingPromptInput] = []
        fitted.reserveCapacity(inputs.count)
        for input in inputs {
            var current = input
            var rounds = 0
            while !EmbeddingWire.surelyFits(current, budget: budget) {
                let data = try await post(
                    "tokenize", body: try EmbeddingWire.tokenizeBody(current.full),
                    connection: connection, timeout: timings.queryRequest
                )
                let tokens = try EmbeddingWire.decodeTokenCount(data)
                if tokens <= budget { break }
                rounds += 1
                current = rounds < 4
                    ? EmbeddingWire.shortened(current, tokens: tokens, budget: budget)
                    : EmbeddingWire.cutToSurelyFit(current, budget: budget)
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
        let (data, response) = try await session.data(for: request)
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
