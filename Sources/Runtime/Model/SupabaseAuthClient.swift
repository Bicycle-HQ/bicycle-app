import Base
import CryptoKit
import Foundation

public struct SupabaseSession: Codable, Sendable, Equatable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date
    public var userID: String
    public var email: String?

    public init(accessToken: String, refreshToken: String, expiresAt: Date, userID: String, email: String?) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.userID = userID
        self.email = email
    }
}

/// The verifier stays on this Mac; the challenge goes to Supabase.
public struct SupabasePKCE: Sendable, Equatable {
    public let verifier: String
    public let challenge: String

    public init(verifier: String) {
        self.verifier = verifier
        challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    /// 32 random bytes, base64url: 43 characters, inside RFC 7636's 43–128.
    public static func generate() -> SupabasePKCE {
        var bytes = [UInt8](repeating: 0, count: 32)
        var generator = SystemRandomNumberGenerator()
        for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255, using: &generator) }
        return SupabasePKCE(verifier: base64URL(Data(bytes)))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Every request carries the publishable key as `apikey`.
public struct SupabaseAuthClient: Sendable {
    public enum Failure: Error, LocalizedError, Equatable {
        case badURL
        case http(Int, String)
        case malformed(String)

        public var errorDescription: String? {
            switch self {
            case .badURL: return "The sign-in address is not valid."
            case let .http(status, message):
                return message.isEmpty ? "Sign-in failed (HTTP \(status))." : message
            case let .malformed(detail): return "Sign-in returned an unreadable answer: \(detail)"
            }
        }
    }

    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    public let baseURL: String
    public let publishableKey: String
    public let redirectURL: String
    private let transport: Transport

    public init(baseURL: String = SupabaseProject.url,
                publishableKey: String = SupabaseProject.publishableKey,
                redirectURL: String = SupabaseProject.redirectURL,
                transport: @escaping Transport = { try await URLSession.shared.data(for: $0) }) {
        self.baseURL = baseURL
        self.publishableKey = publishableKey
        self.redirectURL = redirectURL
        self.transport = transport
    }

    // MARK: - Requests

    public func googleAuthorizeURL(pkce: SupabasePKCE) throws -> URL {
        guard var components = URLComponents(string: baseURL + "/auth/v1/authorize") else { throw Failure.badURL }
        components.queryItems = [
            URLQueryItem(name: "provider", value: "google"),
            URLQueryItem(name: "redirect_to", value: redirectURL),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "s256"),
        ]
        guard let url = components.url else { throw Failure.badURL }
        return url
    }

    public func exchangeCodeRequest(code: String, verifier: String) throws -> URLRequest {
        try post("/auth/v1/token", query: [URLQueryItem(name: "grant_type", value: "pkce")],
                 body: ["auth_code": code, "code_verifier": verifier])
    }

    /// With a `code_challenge` the emailed link returns a PKCE code rather than tokens.
    public func sendEmailCodeRequest(email: String, pkce: SupabasePKCE?) throws -> URLRequest {
        var body: [String: Any] = ["email": email, "create_user": true]
        if let pkce {
            body["code_challenge"] = pkce.challenge
            body["code_challenge_method"] = "s256"
        }
        return try post("/auth/v1/otp", query: [URLQueryItem(name: "redirect_to", value: redirectURL)], body: body)
    }

    public func verifyEmailCodeRequest(email: String, code: String) throws -> URLRequest {
        try post("/auth/v1/verify", query: [], body: ["type": "email", "email": email, "token": code])
    }

    public func refreshRequest(refreshToken: String) throws -> URLRequest {
        try post("/auth/v1/token", query: [URLQueryItem(name: "grant_type", value: "refresh_token")],
                 body: ["refresh_token": refreshToken])
    }

    public func logoutRequest(accessToken: String) throws -> URLRequest {
        var request = try post("/auth/v1/logout", query: [], body: [:])
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func post(_ path: String, query: [URLQueryItem], body: [String: Any]) throws -> URLRequest {
        guard var components = URLComponents(string: baseURL + path) else { throw Failure.badURL }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw Failure.badURL }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(publishableKey, forHTTPHeaderField: "apikey")
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }

    // MARK: - Calls

    public func exchangeCode(_ code: String, verifier: String) async throws -> SupabaseSession {
        try Self.session(from: try await send(exchangeCodeRequest(code: code, verifier: verifier)))
    }

    public func sendEmailCode(to email: String, pkce: SupabasePKCE?) async throws {
        _ = try await send(sendEmailCodeRequest(email: email, pkce: pkce))
    }

    public func verifyEmailCode(email: String, code: String) async throws -> SupabaseSession {
        try Self.session(from: try await send(verifyEmailCodeRequest(email: email, code: code)))
    }

    public func refresh(_ refreshToken: String) async throws -> SupabaseSession {
        try Self.session(from: try await send(refreshRequest(refreshToken: refreshToken)))
    }

    public func logout(accessToken: String) async throws {
        _ = try await send(logoutRequest(accessToken: accessToken))
    }

    private func send(_ request: URLRequest) async throws -> Data {
        #if DEBUG
        Self.logOnce(request)
        #endif
        let (data, response) = try await transport(request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw Failure.http(status, Self.errorMessage(data))
        }
        return data
    }

    /// GoTrue's error bodies use `msg`, `error_description` or `message`.
    static func errorMessage(_ data: Data) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "" }
        for key in ["msg", "error_description", "message", "error"] {
            if let text = object[key] as? String, !text.isEmpty { return text }
        }
        return ""
    }

    public static func session(from data: Data, now: Date = Date()) throws -> SupabaseSession {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure.malformed("not a JSON object")
        }
        return try session(from: object, now: now)
    }

    public static func session(from object: [String: Any], now: Date = Date()) throws -> SupabaseSession {
        func number(_ key: String) -> Double? {
            if let value = object[key] as? Double { return value }
            if let value = object[key] as? Int { return Double(value) }
            if let value = object[key] as? String { return Double(value) }
            return nil
        }
        guard let access = object["access_token"] as? String, !access.isEmpty,
              let refresh = object["refresh_token"] as? String, !refresh.isEmpty
        else { throw Failure.malformed("no tokens") }
        let expiresAt: Date
        if let at = number("expires_at") {
            expiresAt = Date(timeIntervalSince1970: at)
        } else {
            expiresAt = now.addingTimeInterval(number("expires_in") ?? 3600)
        }
        let user = object["user"] as? [String: Any]
        let claims = Self.claims(of: access)
        guard let userID = (user?["id"] as? String) ?? (claims["sub"] as? String) else {
            throw Failure.malformed("no user id")
        }
        let email = (user?["email"] as? String) ?? (claims["email"] as? String)
        return SupabaseSession(accessToken: access, refreshToken: refresh, expiresAt: expiresAt,
                               userID: userID, email: email)
    }

    /// Unverified; read only when a magic-link fragment carries tokens without a user object.
    static func claims(of jwt: String) -> [String: Any] {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return [:] }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        guard let data = Data(base64Encoded: payload),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }

    // MARK: - Callback URLs

    public enum Callback: Equatable {
        case code(String)
        case tokens([String: String])
        case error(String)
        case unrecognised
    }

    public static func parseCallback(_ url: URL) -> Callback {
        guard url.scheme?.lowercased() == SupabaseProject.callbackScheme else { return .unrecognised }
        var fields: [String: String] = [:]
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        for item in components?.queryItems ?? [] { fields[item.name] = item.value ?? "" }
        if let fragment = components?.fragment, !fragment.isEmpty {
            var parser = URLComponents()
            parser.query = fragment
            for item in parser.queryItems ?? [] { fields[item.name] = item.value ?? "" }
        }
        if let error = fields["error_description"] ?? fields["error"], !error.isEmpty {
            return .error(error.replacingOccurrences(of: "+", with: " "))
        }
        if let code = fields["code"], !code.isEmpty { return .code(code) }
        if fields["access_token"] != nil, fields["refresh_token"] != nil { return .tokens(fields) }
        return .unrecognised
    }

    #if DEBUG
    private final class Logged: @unchecked Sendable {
        let lock = NSLock()
        var seen: Set<String> = []
    }
    private static let logged = Logged()

    /// Logs each request shape once, with no token, code or key.
    private static func logOnce(_ request: URLRequest) {
        guard let url = request.url, var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return }
        let key = (request.httpMethod ?? "GET") + " " + components.path
        guard logged.lock.withLock({ logged.seen.insert(key).inserted }) else { return }
        components.queryItems = components.queryItems?.map {
            $0.name == "code_challenge" ? URLQueryItem(name: $0.name, value: "<challenge>") : $0
        }
        var fields: [String] = []
        if let body = request.httpBody,
           let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            fields = object.keys.sorted().map { name in
                let redact = ["email", "token", "auth_code", "code_verifier", "refresh_token", "code_challenge"]
                return redact.contains(name) ? "\(name)=<redacted>" : "\(name)=\(object[name] ?? "")"
            }
        }
        let headers = (request.allHTTPHeaderFields ?? [:]).keys.sorted().joined(separator: ",")
        Trace.line("supabase auth request \(request.httpMethod ?? "GET") \(components.string ?? "") "
                   + "headers[\(headers)] body{\(fields.joined(separator: " "))}")
    }
    #endif
}
