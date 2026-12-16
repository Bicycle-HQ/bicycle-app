import Base
import Runtime
import ChatGPTAuth
import Foundation
import Observation
import Security

/// Kept in the login Keychain and never crosses into CanvasCore.
actor ChatGPTVoiceAccount {
    static let shared = ChatGPTVoiceAccount()

    private let store = KeychainStore()
    private let oauth = ChatGPTOAuthClient(http: URLSessionHTTPClient())
    private var source: ChatGPTCredentialSource<ContinuousClock>
    /// Lets a 401 be reported against the token that request carried.
    private var issued: [(token: String, generation: ChatGPTCredentialGeneration)] = []

    init() {
        let initial = try? store.load()
        source = ChatGPTCredentialSource(initialCredential: initial, store: store, oauth: oauth)
    }

    func isConnected() -> Bool {
        (try? store.load()) != nil
    }

    func connect(onDeviceCode: @escaping @Sendable (String) async -> Void) async throws {
        let login = ChatGPTDeviceLogin(client: oauth)
        let credential = try await login.run { device in
            await onDeviceCode(device.userCode)
        }
        try store.save(credential)
        source = ChatGPTCredentialSource(initialCredential: credential, store: store, oauth: oauth)
        issued = []
        await ChatGPTReconnectNotice.shared.connected()
    }

    func authorize(_ request: inout URLRequest) async throws {
        do {
            let authorization = try await source.authorizeRequest(&request)
            issued.removeAll { $0.token == authorization.accessToken }
            issued.append((authorization.accessToken, authorization.generation))
            if issued.count > 4 { issued.removeFirst(issued.count - 4) }
        } catch ChatGPTCredentialError.authenticationRequired {
            if isConnected() { await ChatGPTReconnectNotice.shared.needsReconnect() }
            throw ChatGPTCredentialError.authenticationRequired
        }
    }

    func recover(_ request: inout URLRequest) async -> Bool {
        if let generation = generation(of: request) {
            await source.reject(generation: generation, disposition: .refresh)
        }
        do {
            try await authorize(&request)
            return true
        } catch {
            return false
        }
    }

    func stillRefused(_ request: URLRequest) async {
        if let generation = generation(of: request) {
            await source.reject(generation: generation, disposition: .authenticationRequired)
        }
        if isConnected() { await ChatGPTReconnectNotice.shared.needsReconnect() }
    }

    private func generation(of request: URLRequest) -> ChatGPTCredentialGeneration? {
        guard let header = request.value(forHTTPHeaderField: "Authorization"),
              header.hasPrefix("Bearer ") else { return nil }
        let token = String(header.dropFirst("Bearer ".count))
        return issued.last(where: { $0.token == token })?.generation
    }

    func disconnect() async throws {
        try await source.logout()
        source = ChatGPTCredentialSource(initialCredential: nil, store: store, oauth: oauth)
    }
}

private struct KeychainStore: ChatGPTTokenStore {
    private static let service = "com.canvas.voice.chatgpt"
    private static let account = "subscription"

    func load() throws(ChatGPTTokenStoreError) -> ChatGPTCredential? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw .unavailable
        }
        guard let credential = try? JSONDecoder().decode(ChatGPTCredential.self, from: data) else {
            throw .malformedStorage
        }
        return credential
    }

    func save(_ credential: ChatGPTCredential) throws(ChatGPTTokenStoreError) {
        guard let data = try? JSONEncoder().encode(credential) else { throw .publicationFailed }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            for (key, value) in attributes { add[key] = value }
            guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw .publicationFailed }
        } else if status != errSecSuccess {
            throw .commitUncertain
        }
    }

    func delete() throws(ChatGPTTokenStoreError) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw .unavailable }
    }
}

/// Separate from the API-key sender: the two credentials are not interchangeable.
struct ChatGPTAuthorizedSender: VoiceStreaming {
    let session: URLSession = .shared

    func stream(_ httpRequest: Base.HTTPRequest) -> AsyncThrowingStream<String, Error> {
        let request = httpRequest.urlRequest
        return AsyncThrowingStream { continuation in
            let task = Task {
                let traceID = ModelTrace.request(component: "voice.chatgpt", request: request)
                do {
                    var authorized = request
                    try await ChatGPTVoiceAccount.shared.authorize(&authorized)
                    VoiceConnectionWarmer.shared.noteRequest(to: authorized.url)
                    defer { VoiceConnectionWarmer.shared.noteRequest(to: authorized.url) }
                    // Shared helper: a 401 refreshes the token and resends once.
                    let (bytes, response) = try await BicycleAuthorization.bytes(for: authorized, session: session)
                    ModelTrace.event(traceID, stage: "response.headers", data: ["status": (response as? HTTPURLResponse)?.statusCode ?? 0])
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        var body = Data()
                        for try await byte in bytes { body.append(byte) }
                        ModelTrace.response(traceID, status: http.statusCode, body: body)
                        throw URLSessionSender.SendError.http(
                            status: http.statusCode,
                            body: String(decoding: body.prefix(2048), as: UTF8.self)
                        )
                    }
                    for try await line in bytes.lines {
                        ModelTrace.line(traceID, line)
                        continuation.yield(line)
                    }
                    ModelTrace.finish(traceID)
                    continuation.finish()
                } catch {
                    ModelTrace.finish(traceID, error: error.localizedDescription)
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Notifies at most once per run, and again only after the account has worked since.
@MainActor
@Observable
final class ChatGPTReconnectNotice {
    static let shared = ChatGPTReconnectNotice()
    static let message = "ChatGPT needs reconnecting. Open Settings → ChatGPT account to sign in again."
    static let claudeMessage = "The Claude subscription token was refused. Replace CLAUDE_CODE_OAUTH_TOKEN "
        + "in ~/.canvas-mac/.env with a fresh token."

    private(set) var needed = false
    @ObservationIgnored private var posted = false
    @ObservationIgnored private var claudePosted = false
    @ObservationIgnored var post: ((_ label: String, _ detail: String) -> Void)?

    private init() {}

    func needsReconnect() {
        needed = true
        guard !posted else { return }
        posted = true
        Trace.line("chatgpt: authentication required — asking to reconnect")
        post?("ChatGPT", Self.message)
    }

    func connected() {
        needed = false
        posted = false
    }

    func claudeSubscriptionRefused() {
        guard !claudePosted else { return }
        claudePosted = true
        post?("Claude", Self.claudeMessage)
    }

    static func install() {
        BicycleAuthorization.installProviders(.init(
            chatGPTRecover: { request in await ChatGPTVoiceAccount.shared.recover(&request) },
            chatGPTStillRefused: { request in await ChatGPTVoiceAccount.shared.stillRefused(request) },
            claudeSubscriptionRefused: { await ChatGPTReconnectNotice.shared.claudeSubscriptionRefused() }
        ))
    }
}
