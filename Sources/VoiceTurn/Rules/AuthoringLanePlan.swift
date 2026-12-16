import Base
import RuntimeCore
import Foundation

public enum AuthoringLanePlan {
    /// Bicycle's fast model on that route, else the setting.
    public static func model(settings: VoiceTuningSettings) -> String {
        settings.usesBicycleAuthoring ? FastMode.modelID : settings.authoringModel
    }

    /// Always the Claude credential: the voice route's resolver returns nil on a ChatGPT subscription.
    public static func credential(settings tuning: VoiceTuningSettings,
                                   accounts: some RouteAccounts) -> VoiceCredential? {
        if tuning.usesBicycleAuthoring { return FastMode.credential }
        switch tuning.authoringRoute {
        case .claudeAccount:
            // Only the Anthropic kinds, so an ambient OpenAI key cannot shadow an explicit Claude selection.
            return accounts.claude()

        case .chatGPTAccount:
            // No token by design: `authorize` attaches the subscription bearer at send time.
            return VoiceCredential(kind: .chatGPTSubscription, token: "")

        case .customEndpoint:
            // A local model takes no key: an empty token sends no Authorization header.
            guard tuning.isAuthoringConfigured,
                  let key = accounts.authoringEndpointKey()
                    ?? (CustomEndpoint.isLocal(base: tuning.authoringEndpointBaseURL) ? "" : nil)
            else { return nil }
            return VoiceCredential(kind: .customAPIKey, token: key,
                                   baseURL: tuning.authoringEndpointBaseURL,
                                   effort: tuning.authoringEndpointEffort)
        }
    }

    /// The header the ChatGPT route cannot carry in its credential; `nil` on every other route.
    public static func authorize(settings: VoiceTuningSettings,
                                  accounts: some RouteAccounts) -> ModelCall.Authorize? {
        guard !settings.usesBicycleAuthoring else { return nil }
        guard settings.authoringRoute == .chatGPTAccount else { return nil }
        return accounts.chatGPTAuthorize
    }

    /// The board's own agent's route; `nil` when that route just refused or has no credential, which sends the job to the agent CLI.
    @MainActor
    public static func fallback(for board: Board?, settings: VoiceTuningSettings,
                                 accounts: some RouteAccounts) async -> ModelFallbackRoute? {
        let agent: Board.Agent
        if case let .headless(boardAgent, _) = board?.target {
            agent = boardAgent
        } else {
            agent = .claude
        }
        let route: AuthoringRoute = agent == .codex ? .chatGPTAccount : .claudeAccount
        guard route != settings.authoringRoute else { return nil }

        switch route {
        case .claudeAccount:
            guard let credential = accounts.claude() else { return nil }
            return ModelFallbackRoute(
                route: route.rawValue, credential: credential,
                model: VoiceTuningSettings.defaultAuthoringModel, authorize: nil)

        case .chatGPTAccount:
            guard await accounts.chatGPTConnected() else { return nil }
            return ModelFallbackRoute(
                route: route.rawValue,
                credential: VoiceCredential(kind: .chatGPTSubscription, token: ""),
                model: VoiceTuningSettings.defaultChatGPTAuthoringModel,
                authorize: accounts.chatGPTAuthorize)

        case .customEndpoint:
            // Never a fallback: it is the route a refusal comes from.
            return nil
        }
    }
}
