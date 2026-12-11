import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

/// Settings › Meetings › "Use my own local model": an OpenAI-compatible
/// server the person already runs on this Mac (a local LLM runner on
/// localhost). Off by default; then the bundled model runs, unchanged.
/// Values live only in this Mac's preferences and never reach logs or
/// analytics.
enum MeetingTitlesLocalEndpointPreferences {
    static let enabledKey = "meetingTitlesLocalEndpointEnabled"
    static let urlKey = "meetingTitlesLocalEndpointURL"
    static let modelKey = "meetingTitlesLocalEndpointModel"

    private static let configurationKey = "meetingTitlesLocalEndpointConfiguration"

    /// Settings edits this value in memory. Publish both fields in one
    /// defaults write so a background job never reads half of a change.
    struct Draft: Equatable {
        var urlString: String
        var model: String

        var validation: Result<MeetingTitlesLocalEndpoint, MeetingTitlesLocalEndpoint.ValidationError> {
            MeetingTitlesLocalEndpoint.validate(urlString: urlString, model: model)
        }

        func apply(userDefaults: UserDefaults = .standard) -> Bool {
            guard case .success = validation else { return false }
            userDefaults.set(["url": urlString, "model": model], forKey: configurationKey)
            return true
        }
    }

    static func saved(userDefaults: UserDefaults = .standard) -> Draft {
        if let pair = userDefaults.dictionary(forKey: configurationKey) {
            return Draft(urlString: pair["url"] as? String ?? "", model: pair["model"] as? String ?? "")
        }
        // Existing installations saved the two fields separately.
        return Draft(
            urlString: userDefaults.string(forKey: urlKey) ?? "",
            model: userDefaults.string(forKey: modelKey) ?? ""
        )
    }

    static func current(userDefaults: UserDefaults = .standard) -> MeetingTitlesLocalEndpoint? {
        guard userDefaults.bool(forKey: enabledKey) else { return nil }
        return try? saved(userDefaults: userDefaults).validation.get()
    }
}

/// The app sends requests only to loopback. The person controls the runner.
struct MeetingTitlesLocalEndpoint: Equatable, Sendable {
    /// The `/chat/completions` URL requests go to. A `localhost` host is
    /// already rewritten to 127.0.0.1, so a hosts-file entry can't send it
    /// anywhere else.
    let chatCompletionsURL: URL
    let model: String

    enum ValidationError: Error, Equatable {
        case empty
        case malformed
        case unsupportedScheme
        case credentialsInURL
        case notLoopback
        case missingModel

        /// Shown under the field in Settings.
        var message: String {
            switch self {
            case .empty: "Enter the server address, like http://127.0.0.1:11434/v1."
            case .malformed: "That address isn't a URL. Try http://127.0.0.1:11434/v1."
            case .unsupportedScheme: "Use an http:// or https:// address."
            case .credentialsInURL: "Leave the user name and password out of the address."
            case .notLoopback: "Use a server on this Mac at 127.0.0.1, ::1 or localhost."
            case .missingModel: "Enter the model name your server uses."
            }
        }
    }

    static let loopbackHosts: Set<String> = ["127.0.0.1", "::1", "localhost"]

    /// Accepts `http(s)://<loopback>[:port][/path]`. A path ending in
    /// `/chat/completions` is used as is; any other path gets
    /// `/chat/completions` appended, and no path gets `/v1/chat/completions`.
    static func validate(urlString: String, model: String) -> Result<MeetingTitlesLocalEndpoint, ValidationError> {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.empty) }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let rawHost = components.host, !rawHost.isEmpty else { return .failure(.malformed) }
        guard scheme == "http" || scheme == "https" else { return .failure(.unsupportedScheme) }
        guard components.user == nil, components.password == nil else { return .failure(.credentialsInURL) }
        var host = rawHost.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        guard loopbackHosts.contains(host) else { return .failure(.notLoopback) }
        let modelName = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !modelName.isEmpty else { return .failure(.missingModel) }

        // Pin the address: "localhost" is resolved here, not by DNS or /etc/hosts.
        let pinnedHost = host == "localhost" ? "127.0.0.1" : host
        let hostPart = pinnedHost.contains(":") ? "[\(pinnedHost)]" : pinnedHost
        var path = components.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        if path.isEmpty {
            path = "/v1/chat/completions"
        } else if !path.hasSuffix("/chat/completions") {
            path += "/chat/completions"
        }
        let portPart = components.port.map { ":\($0)" } ?? ""
        guard let url = URL(string: "\(scheme)://\(hostPart)\(portPart)\(path)"),
              url.host.map({ $0.trimmingCharacters(in: CharacterSet(charactersIn: "[]")) }) == pinnedHost
        else { return .failure(.malformed) }
        return .success(MeetingTitlesLocalEndpoint(chatCompletionsURL: url, model: modelName))
    }

    /// The tested request with this server's `model` added in front.
    func requestBody(from body: Data) -> Data {
        guard body.first == UInt8(ascii: "{") else { return body }
        var data = Data("{\"model\":\(MeetingTitlesPrompt.jsonString(model)),".utf8)
        data.append(body.dropFirst())
        return data
    }
}

/// Talks to the person's own local server. Token counts are a conservative
/// estimate (about three bytes per token): OpenAI-compatible servers have no
/// common tokenize call, and overcounting keeps the fitted transcript inside
/// the bundled model's budget for the fallback.
final class MeetingTitlesLocalEndpointClient: MeetingTitlesEngine, @unchecked Sendable {
    static let defaultRequestTimeout: TimeInterval = 180

    private let endpoint: MeetingTitlesLocalEndpoint
    private let session: URLSession
    private let requestTimeout: TimeInterval

    init(endpoint: MeetingTitlesLocalEndpoint, requestTimeout: TimeInterval = defaultRequestTimeout) {
        self.endpoint = endpoint
        self.requestTimeout = requestTimeout
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        // No proxy, ever: the request must go straight to loopback.
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = requestTimeout
        session = URLSession(configuration: configuration, delegate: MeetingTitlesLlamaServer.NoRedirects(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    static func estimatedTokens(_ text: String) -> Int { (text.utf8.count + 2) / 3 }

    var answeredModelName: String? { endpoint.model }

    func countTokens(_ text: String) async throws -> Int { Self.estimatedTokens(text) }

    func chat(body: Data) async throws -> String {
        var request = URLRequest(url: endpoint.chatCompletionsURL)
        request.httpMethod = "POST"
        request.httpBody = endpoint.requestBody(from: body)
        request.timeoutInterval = requestTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any] else {
            throw MeetingTitlesEngineError.requestFailed
        }
        return message["content"] as? String ?? ""
    }
}

/// Uses the person's local endpoint when one is set and falls back to the
/// bundled helper (`bundled`) when it fails, times out or gives an unusable
/// reply. With no endpoint set it is just the bundled host.
final class MeetingTitlesEndpointRoutingHost: MeetingTitlesEngineHost, @unchecked Sendable {
    let bundled: any MeetingTitlesEngineHost
    private let endpoint: @Sendable () -> MeetingTitlesLocalEndpoint?
    private let makeClient: @Sendable (MeetingTitlesLocalEndpoint) -> any MeetingTitlesEngine

    init(
        bundled: any MeetingTitlesEngineHost,
        endpoint: @escaping @Sendable () -> MeetingTitlesLocalEndpoint? = { MeetingTitlesLocalEndpointPreferences.current() },
        makeClient: @escaping @Sendable (MeetingTitlesLocalEndpoint) -> any MeetingTitlesEngine = {
            MeetingTitlesLocalEndpointClient(endpoint: $0)
        }
    ) {
        self.bundled = bundled
        self.endpoint = endpoint
        self.makeClient = makeClient
    }

    func start() async throws -> any MeetingTitlesEngine {
        guard let endpoint = endpoint() else { return try await bundled.start() }
        return MeetingTitlesFallbackEngine(primary: makeClient(endpoint), fallback: bundled)
    }

    func stop() async { await bundled.stop() }

    func reapOrphaned() async { await bundled.reapOrphaned() }
}

/// The local endpoint first; the bundled helper starts only if it's needed.
final class MeetingTitlesFallbackEngine: MeetingTitlesEngine, @unchecked Sendable {
    private let primary: any MeetingTitlesEngine
    private let fallback: any MeetingTitlesEngineHost
    private let modelLock = NSLock()
    private var lastModelName: String?

    var answeredModelName: String? {
        modelLock.withLock { lastModelName }
    }

    init(primary: any MeetingTitlesEngine, fallback: any MeetingTitlesEngineHost) {
        self.primary = primary
        self.fallback = fallback
    }

    func countTokens(_ text: String) async throws -> Int {
        try await primary.countTokens(text)
    }

    func chat(body: Data) async throws -> String {
        let reason: String
        do {
            let reply = try await primary.chat(body: body)
            if let label = MeetingTitlesGuards.label(fromModelReply: reply), !label.isEmpty {
                modelLock.withLock { lastModelName = primary.answeredModelName }
                return reply
            }
            reason = "unusable_reply"
        } catch {
            try Task.checkCancellation()
            reason = (error as? URLError)?.code == .timedOut ? "timeout" : "request_failed"
        }
        try Task.checkCancellation()
        #if canImport(TranscriptedCore)
        // Local log, a reason code only: no URL, model name or content.
        AppLogger.services.info("Titles local endpoint fell back to bundled model", ["reason": reason])
        #else
        _ = reason
        #endif
        let engine = try await fallback.start()
        let reply = try await engine.chat(body: body)
        modelLock.withLock { lastModelName = engine.answeredModelName }
        return reply
    }
}
