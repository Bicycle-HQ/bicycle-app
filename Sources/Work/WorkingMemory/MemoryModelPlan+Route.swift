import Base
import VoiceTurn
import Foundation

extension MemoryModelPlan {
    /// OpenAI without an API key falls back to the ChatGPT account, which takes no output limit, so the pass enforces the cap.
    /// `nil` when the route has no credential; the pass reports a failed run.
    @MainActor
    package static func route(for board: Board?, settings tuning: VoiceTuningSettings, accounts: some RouteAccounts,
                              choice: WorkingMemoryModelChoice? = nil) async -> MemoryRoute? {
        switch resolve(settings: tuning, board: board, choice: choice) {
        case let .claude(model):
            return accounts.claude().map { MemoryRoute(credential: $0, model: model) }

        case let .openAI(model):
            if let key = accounts.openAIKey() {
                return MemoryRoute(credential: key, model: model)
            }
            guard await accounts.chatGPTConnected() else { return nil }
            return MemoryRoute(credential: VoiceCredential(kind: .chatGPTSubscription, token: ""), model: model,
                               authorize: accounts.chatGPTAuthorize)

        case let .authoringRoute(model):
            guard let credential = AuthoringLanePlan.credential(settings: tuning, accounts: accounts) else { return nil }
            return MemoryRoute(credential: credential, model: model,
                               authorize: AuthoringLanePlan.authorize(settings: tuning, accounts: accounts))
        }
    }

    /// Why `choice` cannot start on `board`, or `nil` when it can; asks `route`, so the credential rules live there only.
    @MainActor
    package static func blocker(_ choice: WorkingMemoryModelChoice, board: Board?, settings tuning: VoiceTuningSettings,
                                accounts: some RouteAccounts) async -> String? {
        guard await route(for: board, settings: tuning, accounts: accounts, choice: choice) == nil else { return nil }
        switch resolve(settings: tuning, board: board, choice: choice) {
        case .claude: return "Needs a Claude API key or sign-in"
        case .openAI: return "Needs an OpenAI API key or ChatGPT sign-in"
        case .authoringRoute:
            return tuning.authoringRoute == .customEndpoint
                ? "Needs your own endpoint set up" : "Needs a Claude API key or sign-in"
        }
    }
}
