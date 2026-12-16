import Base
import CryptoKit
import Foundation
import RuntimeCore

/// One rule: the token's user is the Mac's signed-in Bicycle user. The project signs ES256, so tokens are checked
/// locally against its JWKS, as `saral-backend/auth.py` does; HS256 tokens are refused.
public actor RemoteAuth {
    public enum Refusal: Error, Sendable { case signedOut, malformed, badSignature, expired, wrongUser, noKeys }

    private let signedInUserID: @Sendable () async -> String?
    private var keys: [String: P256.Signing.PublicKey] = [:]
    private var fetchedAt: Date?
    private static let keyLifetime: TimeInterval = 3600
    private static var issuer: String { SupabaseProject.url + "/auth/v1" }

    public init(signedInUserID: @escaping @Sendable () async -> String?) {
        self.signedInUserID = signedInUserID
    }

    /// The token's `exp` when it is accepted.
    public func verify(_ token: String, now: Date = Date()) async -> Result<Date, Refusal> {
        guard let expected = await signedInUserID() else { return .failure(.signedOut) }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3,
              let header = Self.object(parts[0]), let claims = Self.object(parts[1]),
              let signature = Self.base64URL(parts[2]),
              header["alg"] as? String == "ES256", let kid = header["kid"] as? String
        else { return .failure(.malformed) }
        guard let key = await key(kid) else { return .failure(.noKeys) }
        guard let ecdsa = try? P256.Signing.ECDSASignature(rawRepresentation: signature),
              key.isValidSignature(ecdsa, for: Data((parts[0] + "." + parts[1]).utf8))
        else { return .failure(.badSignature) }
        guard claims["iss"] as? String == Self.issuer, Self.audience(claims["aud"]).contains("authenticated"),
              let exp = (claims["exp"] as? NSNumber).map({ Date(timeIntervalSince1970: $0.doubleValue) })
        else { return .failure(.malformed) }
        guard exp > now else { return .failure(.expired) }
        guard claims["sub"] as? String == expected else { return .failure(.wrongUser) }
        return .success(exp)
    }

    /// Refetched after an hour, or for an unknown `kid` (a rotated key) at most once a minute.
    private func key(_ kid: String) async -> P256.Signing.PublicKey? {
        let age = fetchedAt.map { Date().timeIntervalSince($0) } ?? .infinity
        if age > Self.keyLifetime || (keys[kid] == nil && age > 60) { await fetchKeys() }
        return keys[kid]
    }

    private func fetchKeys() async {
        guard let url = URL(string: Self.issuer + "/.well-known/jwks.json"),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let list = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["keys"] as? [[String: Any]]
        else { Trace.line("remote: jwks fetch failed"); return }
        var fresh: [String: P256.Signing.PublicKey] = [:]
        for jwk in list where jwk["kty"] as? String == "EC" && jwk["crv"] as? String == "P-256" {
            guard let kid = jwk["kid"] as? String,
                  let x = (jwk["x"] as? String).flatMap(Self.base64URL),
                  let y = (jwk["y"] as? String).flatMap(Self.base64URL),
                  let key = try? P256.Signing.PublicKey(rawRepresentation: x + y) else { continue }
            fresh[kid] = key
        }
        keys = fresh
        fetchedAt = Date()
    }

    private static func audience(_ value: Any?) -> [String] {
        (value as? [String]) ?? (value as? String).map { [$0] } ?? []
    }

    private static func object(_ part: String) -> [String: Any]? {
        base64URL(part).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    static func base64URL(_ text: String) -> Data? {
        var base = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base += String(repeating: "=", count: (4 - base.count % 4) % 4)
        return Data(base64Encoded: base)
    }
}
