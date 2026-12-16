import AppKit
import Base
import Foundation
import Observation
import Runtime
import Security

/// The token is refreshed two minutes before expiry, within a minute of expiry on `accessToken()`, and once after a refusal.
/// A refusal that survives the refresh signs out and opens the sign-in sheet.
@MainActor
@Observable
final class BicycleAccount {
    static let shared = BicycleAccount()

    private(set) var session: SupabaseSession?

    var isSignedIn: Bool { session != nil }
    var email: String? { session?.email }

    @ObservationIgnored private let client = SupabaseAuthClient()
    @ObservationIgnored private let store = BicycleSessionStore()
    @ObservationIgnored private var refreshing: Task<SupabaseSession?, Never>?
    @ObservationIgnored private var scheduledRefresh: Task<Void, Never>?
    @ObservationIgnored private var emailPKCE: (pkce: SupabasePKCE, at: Date)?
    @ObservationIgnored private var googlePKCE: (pkce: SupabasePKCE, at: Date)?
    /// A preset sets all five parts but may move fewer, so a newer choice cancels it by `touched`. Dropped when the sheet closes unsigned.
    @ObservationIgnored private var afterSignIn: [(parts: Set<BicycleMove.Part>, touched: Set<BicycleMove.Part>,
                                                   action: @MainActor () -> Void)] = []
    @ObservationIgnored private var notMovedClear: Task<Void, Never>?
    @ObservationIgnored private var started = false

    private(set) var pendingParts: Set<BicycleMove.Part> = []
    private(set) var notMovedParts: Set<BicycleMove.Part> = []

    private init() {}

    func start() {
        guard !started else { return }
        started = true
        BicycleAuthorization.install(.init(
            refresh: { await BicycleAccount.shared.refreshNow()?.accessToken },
            unauthorized: { await BicycleAccount.shared.handleStillRefused() }
        ))
        if let stored = store.load() { adopt(stored, save: false) }
        if let session, session.expiresAt.timeIntervalSinceNow < 60 {
            Task { _ = await refreshNow() }
        }
    }

    // MARK: - Tokens

    func accessToken() async -> String? {
        guard let current = session else { return nil }
        if current.expiresAt.timeIntervalSinceNow > 60 { return current.accessToken }
        return await refreshNow()?.accessToken
    }

    /// Concurrent callers share one request. A 4xx signs out on this Mac; a network failure keeps the session.
    func refreshNow() async -> SupabaseSession? {
        if let refreshing { return await refreshing.value }
        guard let current = session else { return nil }
        let task = Task { @MainActor () -> SupabaseSession? in
            do {
                let fresh = try await client.refresh(current.refreshToken)
                adopt(fresh, save: true)
                Trace.line("bicycle sign-in: token refreshed")
                return fresh
            } catch let SupabaseAuthClient.Failure.http(status, _) where (400..<500).contains(status) {
                Trace.line("bicycle sign-in: refresh refused (HTTP \(status)) — signed out")
                clearLocally()
                sessionRefused = true
                return nil
            } catch {
                Trace.line("bicycle sign-in: refresh failed — \(error.localizedDescription)")
                return nil
            }
        }
        refreshing = task
        let result = await task.value
        refreshing = nil
        return result
    }

    private func adopt(_ new: SupabaseSession, save: Bool) {
        var merged = new
        if merged.email == nil, session?.userID == new.userID { merged.email = session?.email }
        session = merged
        if save { store.save(merged) }
        BicycleAuthorization.setToken(merged.accessToken)
        scheduleRefresh(for: merged)
    }

    private func scheduleRefresh(for session: SupabaseSession) {
        scheduledRefresh?.cancel()
        let wait = max(5, session.expiresAt.timeIntervalSinceNow - 120)
        scheduledRefresh = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            _ = await self?.refreshNow()
        }
    }

    private func clearLocally() {
        scheduledRefresh?.cancel()
        scheduledRefresh = nil
        session = nil
        store.clear()
        BicycleAuthorization.setToken(nil)
    }

    /// Lets the next refused request tell the person had a session.
    @ObservationIgnored private var sessionRefused = false

    /// Opens sign-in only for a person whose session is now refused; never for someone who never signed in, or during onboarding.
    private func handleStillRefused() {
        let hadSession = session != nil || sessionRefused
        sessionRefused = false
        clearLocally()
        guard hadSession else {
            Trace.line("bicycle sign-in: Bicycle Cloud refused a request while signed out — not asking")
            return
        }
        guard !OnboardingPanel.shared.isShowing else {
            Trace.line("bicycle sign-in: Bicycle Cloud refused the request after a refresh — onboarding is open, not asking")
            return
        }
        Trace.line("bicycle sign-in: Bicycle Cloud refused the request after a refresh — asking to sign in")
        BicycleSignInPanel.shared.show()
    }

    // MARK: - Signing in

    /// PKCE: the verifier never leaves this Mac. A second call replaces the pending verifier.
    func signInWithGoogle() async throws {
        let pkce = SupabasePKCE.generate()
        let url = try client.googleAuthorizeURL(pkce: pkce)
        googlePKCE = (pkce, Date())
        guard NSWorkspace.shared.open(url) else {
            googlePKCE = nil
            throw SupabaseAuthClient.Failure.malformed("the browser did not open")
        }
        Trace.line("bicycle sign-in: Google sign-in opened in the browser")
    }

    func sendEmailCode(to email: String) async throws {
        let pkce = SupabasePKCE.generate()
        try await client.sendEmailCode(to: email, pkce: pkce)
        emailPKCE = (pkce, Date())
    }

    func verifyEmailCode(email: String, code: String) async throws {
        signedIn(try await client.verifyEmailCode(email: email, code: code), method: "email_code")
    }

    /// When both verifiers are pending, the newer is tried first.
    func handleCallback(_ url: URL) {
        guard url.host?.lowercased() == "auth-callback" else { return }
        Task { @MainActor in
            do {
                switch SupabaseAuthClient.parseCallback(url) {
                case let .code(code):
                    let pending = [(googlePKCE, "google"), (emailPKCE, "email_link")]
                        .compactMap { entry, method in entry.map { (pkce: $0.pkce, at: $0.at, method: method) } }
                        .sorted { $0.at > $1.at }
                    guard !pending.isEmpty else {
                        throw SupabaseAuthClient.Failure.malformed("this link was requested from another window")
                    }
                    var firstError: Error?
                    for candidate in pending {
                        do {
                            signedIn(try await client.exchangeCode(code, verifier: candidate.pkce.verifier),
                                     method: candidate.method)
                            firstError = nil
                            break
                        } catch {
                            firstError = firstError ?? error
                        }
                    }
                    if let firstError { throw firstError }
                case let .tokens(fields):
                    signedIn(try SupabaseAuthClient.session(from: fields),
                             method: googlePKCE != nil ? "google" : "email_link")
                case let .error(message):
                    throw SupabaseAuthClient.Failure.http(400, message)
                case .unrecognised:
                    return
                }
                NSApp.activate(ignoringOtherApps: true)
            } catch {
                Trace.line("bicycle sign-in: callback failed — \(error.localizedDescription)")
                BicycleSignInPanel.shared.show(error: error.localizedDescription)
            }
        }
    }

    private func signedIn(_ new: SupabaseSession, method: String) {
        emailPKCE = nil
        googlePKCE = nil
        sessionRefused = false
        adopt(new, save: true)
        Trace.line("bicycle sign-in: signed in")
        // Launch skips the voice list while signed out.
        Task { await BicycleVoiceCatalogue.refresh() }
        ProductAnalytics.shared.signedIn(userID: new.userID, method: method)
        // Taken before the window closes: closing it drops the queue.
        let pending = afterSignIn
        afterSignIn = []
        pendingParts = []
        BicycleSignInPanel.shared.close()
        for entry in pending { entry.action() }
    }

    func signOut() async {
        let token = session?.accessToken
        clearLocally()
        if let token { try? await client.logout(accessToken: token) }
        Trace.line("bicycle sign-in: signed out")
        ProductAnalytics.shared.signedOut()
    }

    // MARK: - The gate

    /// A sheet closed without signing in drops it. `move` is passed even when not `needed`: any choice cancels waiting actions on the same parts.
    func requireSignIn(_ move: BicycleMove, when needed: Bool, then action: @escaping @MainActor () -> Void) {
        let parts = move.parts
        cancelPending(move.touched)
        guard needed, !isSignedIn else {
            action()
            return
        }
        afterSignIn.append((parts, move.touched.union(parts), action))
        pendingParts.formUnion(parts)
        notMovedParts.subtract(parts)
        BicycleSignInPanel.shared.show(move: move)
    }

    /// Matched on everything each action sets, not only what it moves: a preset that moves nothing still writes all five routes.
    private func cancelPending(_ parts: Set<BicycleMove.Part>) {
        guard !parts.isEmpty else { return }
        let dropped = afterSignIn.filter { !$0.touched.isDisjoint(with: parts) }
        guard !dropped.isEmpty else { return }
        afterSignIn.removeAll { !$0.touched.isDisjoint(with: parts) }
        pendingParts = Set(afterSignIn.flatMap(\.parts))
        BicycleSignInPanel.shared.dropMove(Set(dropped.flatMap(\.parts)))
    }

    func signInSheetClosed() {
        afterSignIn = []
        guard !pendingParts.isEmpty else { return }
        notMovedParts.formUnion(pendingParts)
        pendingParts = []
        notMovedClear?.cancel()
        notMovedClear = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.notMovedParts = []
        }
    }
}

/// This device only.
private struct BicycleSessionStore {
    private static let service = "com.canvas.saral.account"
    private static let account = "session"

    private var base: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
        ]
    }

    func load() -> SupabaseSession? {
        var query = base
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(SupabaseSession.self, from: data)
    }

    func save(_ session: SupabaseSession) {
        guard let data = try? JSONEncoder().encode(session) else { return }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(base as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = base
            for (key, value) in attributes { item[key] = value }
            SecItemAdd(item as CFDictionary, nil)
        }
    }

    func clear() {
        SecItemDelete(base as CFDictionary)
    }
}
