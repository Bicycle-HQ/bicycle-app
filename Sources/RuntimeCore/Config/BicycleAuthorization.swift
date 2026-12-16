import Base
import Foundation

/// Only Bicycle requests are touched. A 401 (or a refused WebSocket handshake, 403) refreshes once and retries once.
public enum BicycleAuthorization {
    /// `refresh` returns the new token or nil; `unauthorized` runs when a retried request is still refused.
    public struct Hooks: Sendable {
        public var refresh: @Sendable () async -> String?
        public var unauthorized: @Sendable () async -> Void

        public init(refresh: @escaping @Sendable () async -> String?,
                    unauthorized: @escaping @Sendable () async -> Void) {
            self.refresh = refresh
            self.unauthorized = unauthorized
        }
    }

    #if !os(WASI)
    /// A Claude subscription token is static, so its 401 is not retried.
    public struct ProviderHooks: Sendable {
        public var chatGPTRecover: @Sendable (inout URLRequest) async -> Bool
        public var chatGPTStillRefused: @Sendable (URLRequest) async -> Void
        public var claudeSubscriptionRefused: @Sendable () async -> Void

        public init(chatGPTRecover: @escaping @Sendable (inout URLRequest) async -> Bool,
                    chatGPTStillRefused: @escaping @Sendable (URLRequest) async -> Void,
                    claudeSubscriptionRefused: @escaping @Sendable () async -> Void) {
            self.chatGPTRecover = chatGPTRecover
            self.chatGPTStillRefused = chatGPTStillRefused
            self.claudeSubscriptionRefused = claudeSubscriptionRefused
        }
    }
    #endif

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var token: String?
        var hooks: Hooks?
        #if !os(WASI)
        var providerHooks: ProviderHooks?
        #endif
    }

    private static let state = State()

    /// A subprocess the app starts (the video narrator) gets the token in this variable.
    public static let environmentKey = "SARAL_ACCESS_TOKEN"

    public static func install(_ hooks: Hooks) {
        state.lock.withLock { state.hooks = hooks }
    }

    #if !os(WASI)
    public static func installProviders(_ hooks: ProviderHooks) {
        state.lock.withLock { state.providerHooks = hooks }
    }
    #endif

    public static func isChatGPT(_ url: URL?) -> Bool {
        guard let host = url?.host?.lowercased() else { return false }
        return host == "chatgpt.com" || host.hasSuffix(".chatgpt.com")
    }

    // URLRequest is FoundationNetworking, which WASI lacks.
    #if !os(WASI)
    static func isClaudeSubscription(_ request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: "anthropic-beta")?.contains("oauth-2025-04-20") == true
            && request.value(forHTTPHeaderField: "Authorization") != nil
    }

    /// Nil when the request is not a subscription request, so the caller keeps the first response.
    private static func providerRetry<Value>(
        _ sent: URLRequest, send: (URLRequest) async throws -> (Value, URLResponse)
    ) async throws -> (Value, URLResponse)? {
        guard let hooks = state.lock.withLock({ state.providerHooks }) else { return nil }
        if isChatGPT(sent.url) {
            var retry = sent
            guard await hooks.chatGPTRecover(&retry) else {
                Trace.line("chatgpt: HTTP 401 and the token did not refresh — the account needs reconnecting")
                return nil
            }
            Trace.line("chatgpt: HTTP 401 — refreshed the token, sending once more")
            let second = try await send(retry)
            if isRefusal(second.1) {
                Trace.line("chatgpt: HTTP 401 again after a refresh — the account needs reconnecting")
                await hooks.chatGPTStillRefused(retry)
            }
            return second
        }
        if isClaudeSubscription(sent) {
            Trace.line("claude subscription: HTTP 401 — the token needs replacing")
            await hooks.claudeSubscriptionRefused()
        }
        return nil
    }

    #endif

    public static func setToken(_ token: String?) {
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        state.lock.withLock { state.token = (trimmed?.isEmpty ?? true) ? nil : trimmed }
    }

    /// With none, no header is sent; Bicycle accepts that while its sign-in requirement is off.
    public static var token: String? {
        if let token = state.lock.withLock({ state.token }) { return token }
        let env = ProcessInfo.processInfo.environment[environmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (env?.isEmpty ?? true) ? nil : env
    }

    /// ws/wss count as http/https.
    public static func isBicycle(_ url: URL?) -> Bool {
        guard let url, let host = url.host?.lowercased(),
              let gateway = URL(string: BicycleGateway.baseURL),
              let gatewayHost = gateway.host?.lowercased(), host == gatewayHost
        else { return false }
        return port(of: url) == port(of: gateway)
    }

    private static func port(of url: URL) -> Int? {
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "https", "wss": return 443
        case "http", "ws": return 80
        default: return nil
        }
    }

    // URLRequest and URLSession are FoundationNetworking, which WASI lacks; the web host uses `fetch`.
    #if !os(WASI)
    /// Keeps an existing Authorization header. The one place `TurnTracing.headers` are added to Bicycle requests.
    public static func authorize(_ request: inout URLRequest) {
        guard isBicycle(request.url) else { return }
        traced(&request)
        guard request.value(forHTTPHeaderField: "Authorization") == nil, let token else { return }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    /// A retry keeps the `traceparent` it already has.
    public static func traced(_ request: inout URLRequest) {
        guard request.value(forHTTPHeaderField: "traceparent") == nil else { return }
        for (name, value) in TurnTracing.headers(path: request.url?.path ?? "") {
            request.setValue(value, forHTTPHeaderField: name)
        }
    }

    public static func authorized(_ request: URLRequest) -> URLRequest {
        var copy = request
        authorize(&copy)
        return copy
    }
    #endif

    /// With no new token, the app is told the person is signed out.
    public static func recoverFromRefusal() async -> Bool {
        guard let hooks = state.lock.withLock({ state.hooks }) else { return false }
        if let fresh = await hooks.refresh() {
            setToken(fresh)
            return true
        }
        await hooks.unauthorized()
        return false
    }

    public static func reportStillRefused() async {
        guard let hooks = state.lock.withLock({ state.hooks }) else { return }
        await hooks.unauthorized()
    }

    #if !os(WASI)
    static func isRefusal(_ response: URLResponse?) -> Bool {
        (response as? HTTPURLResponse)?.statusCode == 401
    }

    public static func data(for request: URLRequest,
                            session: URLSession = .shared) async throws -> (Data, URLResponse) {
        let first = authorized(request)
        let (data, response) = try await session.data(for: first)
        guard isRefusal(response) else { return (data, response) }
        guard isBicycle(first.url) else {
            return try await providerRetry(first, send: { try await session.data(for: $0) }) ?? (data, response)
        }
        guard await recoverFromRefusal() else { return (data, response) }
        var retry = request
        retry.setValue(nil, forHTTPHeaderField: "Authorization")
        authorize(&retry)
        let second = try await session.data(for: retry)
        if isRefusal(second.1) { await reportStillRefused() }
        return second
    }

    /// The refused stream is dropped unread.
    public static func bytes(for request: URLRequest,
                             session: URLSession = .shared) async throws -> (URLSession.AsyncBytes, URLResponse) {
        let first = authorized(request)
        let (bytes, response) = try await session.bytes(for: first)
        guard isRefusal(response) else { return (bytes, response) }
        guard isBicycle(first.url) else {
            return try await providerRetry(first, send: { try await session.bytes(for: $0) }) ?? (bytes, response)
        }
        guard await recoverFromRefusal() else { return (bytes, response) }
        var retry = request
        retry.setValue(nil, forHTTPHeaderField: "Authorization")
        authorize(&retry)
        let second = try await session.bytes(for: retry)
        if isRefusal(second.1) { await reportStillRefused() }
        return second
    }

    public static func webSocketRequest(_ url: URL, protocols: [String]) -> URLRequest {
        var request = URLRequest(url: url)
        if !protocols.isEmpty {
            request.setValue(protocols.joined(separator: ", "), forHTTPHeaderField: "Sec-WebSocket-Protocol")
        }
        authorize(&request)
        return request
    }
    #endif
}

#if !os(WASI)
/// Both sockets begin with a receive, so a refused handshake surfaces on the first `receive()`, before anything is sent.
public final class BicycleWebSocketConnection: @unchecked Sendable {
    private let url: URL
    private let protocols: [String]
    private let session: URLSession
    private let lock = NSLock()
    private var task: URLSessionWebSocketTask
    private var received = false
    private var retried = false
    private var closed = false

    public init(url: URL, protocols: [String], session: URLSession = .shared) {
        self.url = url
        self.protocols = protocols
        self.session = session
        task = session.webSocketTask(with: BicycleAuthorization.webSocketRequest(url, protocols: protocols))
        task.resume()
    }

    private var current: URLSessionWebSocketTask { lock.withLock { task } }

    public func send(_ message: URLSessionWebSocketTask.Message) async throws {
        try await current.send(message)
    }

    public func receive() async throws -> URLSessionWebSocketTask.Message {
        let live = current
        do {
            let message = try await live.receive()
            lock.withLock { received = true }
            return message
        } catch {
            let status = (live.response as? HTTPURLResponse)?.statusCode
            let refused = status == 401 || status == 403
            let mayRetry = lock.withLock { !received && !retried && !closed }
            guard refused, BicycleAuthorization.isBicycle(url) else { throw error }
            guard mayRetry else {
                if lock.withLock({ retried }) { await BicycleAuthorization.reportStillRefused() }
                throw error
            }
            lock.withLock { retried = true }
            Trace.line("bicycle socket refused (HTTP \(status ?? 0)) — refreshing the token once")
            guard await BicycleAuthorization.recoverFromRefusal() else { throw error }
            let reopened = session.webSocketTask(
                with: BicycleAuthorization.webSocketRequest(url, protocols: protocols))
            let isClosed = lock.withLock { () -> Bool in
                if !closed { task = reopened }
                return closed
            }
            guard !isClosed else { throw error }
            reopened.resume()
            return try await receive()
        }
    }

    public func cancel(with code: URLSessionWebSocketTask.CloseCode) {
        let live = lock.withLock { () -> URLSessionWebSocketTask in
            closed = true
            return task
        }
        live.cancel(with: code, reason: nil)
    }
}
#endif
