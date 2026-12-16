import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

/// Opens the cloud voice host before the first turn and keeps it warm (first token ~781 ms cold vs ~291 ms warm). Not for loopback hosts.
public enum VoiceConnectionWarmup {
    /// Below common load-balancer and client-pool idle timeouts.
    public static let keepAliveInterval: TimeInterval = 45

    /// No credentials, no body, no model call.
    public struct Target: Sendable, Equatable {
        public let url: URL
        public let method: String

        public init(url: URL, method: String) {
            self.url = url
            self.method = method
        }
    }

    /// Derived from `VoiceRequest.endpointURL(for:)`, so the two cannot name different hosts.
    public static func target(for credential: VoiceCredential) -> Target? {
        guard let chat = try? VoiceRequest.endpointURL(for: credential),
              var components = URLComponents(url: chat, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = components.host, !host.isEmpty, !isLoopback(host)
        else { return nil }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil

        if credential.kind == .bicycleFastMode {
            // Bicycle's `GET <base>/` answers 200 without touching a model.
            let basePath = credential.baseURL
                .flatMap { URLComponents(string: $0.trimmingCharacters(in: .whitespacesAndNewlines))?.path }
                ?? ""
            let trimmed = basePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            components.path = trimmed.isEmpty ? "/" : "/" + trimmed + "/"
            return components.url.map { Target(url: $0, method: "GET") }
        }

        // The origin sets up TCP + TLS; the status does not matter.
        components.path = "/"
        return components.url.map { Target(url: $0, method: "HEAD") }
    }

    /// Follows `VoicePipelineFactory.build`'s route choice; token-less because only the host matters.
    public static func target(for settings: VoiceTuningSettings) -> Target? {
        routeCredential(for: settings).flatMap(target(for:))
    }

    static func routeCredential(for settings: VoiceTuningSettings) -> VoiceCredential? {
        if settings.usesBicycleVoice { return FastMode.credential }
        switch settings.modelChoice {
        case .claudeHaiku:
            // OAuth and API key both post to the Anthropic host.
            return VoiceCredential(kind: .anthropicAPIKey, token: "")
        case .gpt41MiniAPI:
            return VoiceCredential(kind: .openAIAPIKey, token: "")
        case .gpt54MiniChatGPT, .gpt56LunaChatGPT:
            return VoiceCredential(kind: .chatGPTSubscription, token: "")
        case .customEndpoint:
            let base = settings.resolvedVoiceEndpointBaseURL
            guard !base.isEmpty else { return nil }
            return VoiceCredential(kind: .customAPIKey, token: "", baseURL: base)
        case .cursorAgent:
            return VoiceCredential(kind: .cursorCLI, token: "", baseURL: "http://127.0.0.1/")
        }
    }

    static func isLoopback(_ host: String) -> Bool {
        let name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if name == "localhost" || name.hasSuffix(".localhost") { return true }
        if name == "::1" || name == "0.0.0.0" || name == "::" { return true }
        let v4 = name.hasPrefix("::ffff:") ? String(name.dropFirst("::ffff:".count)) : name
        let octets = v4.split(separator: ".")
        return octets.count == 4 && octets.allSatisfy { UInt8($0) != nil } && octets.first == "127"
    }
}

/// Clock and sleep are injected so tests run in virtual time.
public actor ConnectionKeepAlive {
    public typealias Clock = @Sendable () -> Date
    public typealias Sleep = @Sendable (TimeInterval) async throws -> Void

    private let interval: TimeInterval
    private let now: Clock
    private let sleep: Sleep
    private let ping: @Sendable () async -> Void
    private var lastUse: Date
    private var task: Task<Void, Never>?
    private var stopped = false

    public init(interval: TimeInterval = VoiceConnectionWarmup.keepAliveInterval,
                now: @escaping Clock = { Date() },
                sleep: @escaping Sleep = { try await sleepWithoutStalling(seconds: $0) },
                ping: @escaping @Sendable () async -> Void) {
        self.interval = interval
        self.now = now
        self.sleep = sleep
        self.ping = ping
        self.lastUse = now()
    }

    public var isRunning: Bool { task != nil }

    /// One keep-alive serves one conversation: after `stop()`, even one that came first, it does nothing.
    @discardableResult
    public func start() -> Task<Void, Never> {
        if stopped { return Task {} }
        if let task { return task }
        let task = Task { await self.run() }
        self.task = task
        return task
    }

    public func noteUse() {
        lastUse = max(lastUse, now())
    }

    public func stop() {
        stopped = true
        task?.cancel()
        task = nil
    }

    private func run() async {
        await ping()
        lastUse = now()
        while !Task.isCancelled {
            let wait = lastUse.addingTimeInterval(interval).timeIntervalSince(now())
            if wait > 0 {
                do { try await sleep(wait) } catch { break }
                continue
            }
            await ping()
            lastUse = now()
        }
        // A sleep that throws ends the loop without `stop()`.
        task = nil
    }
}
