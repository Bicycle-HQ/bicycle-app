import Base
import Runtime
import Foundation
import Synchronization

/// Whether a background route (harness + model) can launch. `BackgroundRoutePlan` reads it to choose only
/// launchable routes, the pickers read `offers`, and `DispatchLauncher` refuses on it as a backstop.
/// Facts come from what the CLIs leave on disk; a fact Bicycle cannot read is `nil` and never blocks a run.
public enum RouteLaunchCheck {
    public struct Facts: Sendable, Equatable {
        public var installed: Bool?
        public var signedIn: Bool?
        /// Models this account may use; `nil` when the CLI publishes no list.
        public var models: Set<String>?
        /// The account kind the CLI reports (e.g. `chatgpt`), for the trace and the spoken line.
        public var account: String?

        public init(installed: Bool? = nil, signedIn: Bool? = nil, models: Set<String>? = nil,
                    account: String? = nil) {
            self.installed = installed
            self.signedIn = signedIn
            self.models = models
            self.account = account
        }
    }

    public enum Failure: Sendable, Equatable {
        case notInstalled
        case notSignedIn
        case modelUnavailable(String)
    }

    /// `nil` when the route can launch.
    public static func failure(verb: LookupVerb, model: String, facts: Facts) -> Failure? {
        if facts.installed == false { return .notInstalled }
        if facts.signedIn == false { return .notSignedIn }
        if let models = facts.models, !model.isEmpty, !models.contains(model) { return .modelUnavailable(model) }
        return nil
    }

    /// `failure` over `facts`; a failure re-reads once, so a fresh install or sign-in is never refused on a stale answer.
    public static func failure(verb: LookupVerb, model: String,
                               facts: (LookupVerb) -> Facts) -> Failure? {
        guard let failed = failure(verb: verb, model: model, facts: facts(verb)) else { return nil }
        guard forgetCached() else { return failed }
        return failure(verb: verb, model: model, facts: facts(verb))
    }

    /// The pickers' filter: a model this account cannot run is not offered; unknown facts never hide one.
    public static func offers(_ verb: LookupVerb, model: String) -> Bool {
        if case .modelUnavailable = failure(verb: verb, model: model, facts: liveFacts(verb)) { return false }
        return true
    }

    /// e.g. "Codex can't run gpt-6-sol on your ChatGPT account".
    public static func problem(_ failure: Failure, verb: LookupVerb, account: String?) -> String {
        let name = verb.displayName
        switch failure {
        case .notInstalled: return "\(name) isn't installed on this Mac"
        case .notSignedIn: return "\(name) isn't signed in"
        case let .modelUnavailable(model):
            let on = account == "chatgpt" ? "your ChatGPT account" : "this account"
            return "\(name) can't run \(model) on \(on)"
        }
    }

    /// The spoken question when nothing launchable is left to choose.
    public static func question(_ failure: Failure, verb: LookupVerb, account: String?) -> String {
        switch failure {
        case .modelUnavailable: "\(problem(failure, verb: verb, account: account)). Which model should I use?"
        case .notInstalled, .notSignedIn:
            "\(problem(failure, verb: verb, account: account)). Which agent should I use instead?"
        }
    }

    static func reason(_ failure: Failure) -> String {
        switch failure {
        case .notInstalled: "not installed"
        case .notSignedIn: "not signed in"
        case let .modelUnavailable(model): "\(model) not in this account's model list"
        }
    }

    // MARK: - Live facts, cached briefly so the voice path adds no delay

    private struct Cached { var at: Date; var facts: Facts }
    private static let cache = Mutex<[String: Cached]>([:])
    /// Facts live for an hour; a failed check re-reads once.
    static let freshFor: TimeInterval = 60 * 60

    /// Drops every cached fact; `true` when there was something to drop.
    @discardableResult
    public static func forgetCached() -> Bool {
        cache.withLock { cached in
            defer { cached.removeAll() }
            return !cached.isEmpty
        }
    }

    public static func liveFacts(_ verb: LookupVerb) -> Facts {
        let now = Date()
        if let hit = cache.withLock({ $0[verb.rawValue] }), now.timeIntervalSince(hit.at) < freshFor {
            return hit.facts
        }
        let facts = readFacts(verb)
        cache.withLock { $0[verb.rawValue] = Cached(at: now, facts: facts) }
        return facts
    }

    static func readFacts(_ verb: LookupVerb,
                          environment: [String: String] = ProcessInfo.processInfo.environment) -> Facts {
        switch verb {
        case .codex:
            let account = AgentAuthMode.codex(environment: environment)
            return Facts(installed: CodexRunner.Options().resolvedBinary() != nil,
                         signedIn: account != nil,
                         models: CodexModelList.listed(path: CodexModelList.cachePath(environment: environment)),
                         account: account)
        case .claude:
            let installed = SessionDiscovery.candidateBinaries.contains { FileManager.default.isExecutableFile(atPath: $0) }
            let account = AgentAuthMode.claude(environment: environment)
            // Only a positive sign is trusted: the login may live in the Keychain, so absence is unknown.
            var signedIn: Bool?
            if account != "cli_login" {
                signedIn = true
            } else if let data = FileManager.default.contents(atPath: NSHomeDirectory() + "/.claude.json"),
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      object["oauthAccount"] != nil {
                signedIn = true
            }
            return Facts(installed: installed, signedIn: signedIn, models: nil, account: account)
        default:
            guard let agent = CustomAgents.agent(for: verb) else { return Facts() }
            return Facts(installed: CustomAgentStore.executable(agent.command) != nil)
        }
    }
}
