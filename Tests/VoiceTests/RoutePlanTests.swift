import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import VoiceTurn
@testable import Compose
@testable import Work

// The route rules that left `AppRoutes`.

private struct FakeAccounts: RouteAccounts {
    var claudeCredential: VoiceCredential?
    var subscription: VoiceCredential?
    var openAI: VoiceCredential?
    var endpointKey: String?
    var connected = false

    func claude() -> VoiceCredential? { claudeCredential }
    func claudeSubscription() -> VoiceCredential? { subscription }
    func openAIKey() -> VoiceCredential? { openAI }
    func authoringEndpointKey() -> String? { endpointKey }
    func chatGPTConnected() async -> Bool { connected }
    var chatGPTAuthorize: ModelCall.Authorize { { _ in } }
}

private let apiKey = VoiceCredential(kind: .anthropicAPIKey, token: "sk-ant")
private let oauth = VoiceCredential(kind: .claudeOAuth, token: "oauth")
private let claudeBoard = Board(name: "c", cwd: "/r", target: .headless(agent: .claude, sessionID: UUID()))
private let codexBoard = Board(name: "x", cwd: "/r", target: .headless(agent: .codex, sessionID: UUID()))

private func settings(_ route: AuthoringRoute, speed: SpeedMode = .ownSubscription, model: String = "m",
                      baseURL: String = "", memory: String? = nil) -> VoiceTuningSettings {
    VoiceTuningSettings(firstChunkCharacters: 40, authoringRoute: route, authoringModel: model,
                        authoringEndpointBaseURL: baseURL, authoringSpeed: speed, workingMemoryModel: memory)
}

@Suite("Route plans — the author's, the memory manager's and the repair's routes")
struct RoutePlanTests {

    @Test("credential sources: the repo .env wins over the environment; within a source the OAuth token wins")
    func credentialSourceOrder() {
        let repo = ["ANTHROPIC_API_KEY": " sk-ant ", "OPENAI_API_KEY": ""]
        let environment = ["CLAUDE_CODE_OAUTH_TOKEN": "oauth", "OPENAI_API_KEY": "sk-oa"]
        #expect(CredentialSources.claude(in: [repo, environment]) == apiKey)
        #expect(CredentialSources.claude(in: [repo.merging(["CLAUDE_CODE_OAUTH_TOKEN": "oauth"]) { $1 }])
                == oauth)
        #expect(CredentialSources.claudeSubscription(in: [repo, environment]) == oauth)
        #expect(CredentialSources.openAIKey(in: [repo, environment])
                == VoiceCredential(kind: .openAIAPIKey, token: "sk-oa"))
    }

    @Test("authoring credential and model: Bicycle's fast route, the Claude account, a configured endpoint")
    func authoringCredentialAndModel() {
        let accounts = FakeAccounts(claudeCredential: apiKey, endpointKey: "key")
        #expect(AuthoringLanePlan.credential(settings: settings(.claudeAccount, speed: .fast), accounts: accounts)
                == FastMode.credential)
        #expect(AuthoringLanePlan.model(settings: settings(.claudeAccount, speed: .fast)) == FastMode.modelID)
        #expect(AuthoringLanePlan.credential(settings: settings(.claudeAccount), accounts: accounts) == apiKey)
        #expect(AuthoringLanePlan.model(settings: settings(.claudeAccount)) == "m")
        #expect(AuthoringLanePlan.credential(settings: settings(.chatGPTAccount), accounts: accounts)
                == VoiceCredential(kind: .chatGPTSubscription, token: ""))
        let endpoint = AuthoringLanePlan.credential(settings: settings(.customEndpoint, baseURL: "https://e"),
                                                    accounts: accounts)
        #expect(endpoint?.kind == .customAPIKey && endpoint?.token == "key" && endpoint?.baseURL == "https://e")
        #expect(AuthoringLanePlan.credential(settings: settings(.customEndpoint), accounts: accounts) == nil)
    }

    @Test("authoring authorize: only the ChatGPT account on its own speed attaches a bearer")
    func authoringAuthorize() {
        let accounts = FakeAccounts()
        #expect(AuthoringLanePlan.authorize(settings: settings(.chatGPTAccount), accounts: accounts) != nil)
        #expect(AuthoringLanePlan.authorize(settings: settings(.chatGPTAccount, speed: .fast), accounts: accounts) == nil)
        #expect(AuthoringLanePlan.authorize(settings: settings(.claudeAccount), accounts: accounts) == nil)
    }

    @Test("authoring fallback: the board's own agent's route, never the one that refused")
    @MainActor func authoringFallback() async {
        let accounts = FakeAccounts(claudeCredential: apiKey, connected: true)
        let toClaude = await AuthoringLanePlan.fallback(for: claudeBoard, settings: settings(.chatGPTAccount),
                                                        accounts: accounts)
        #expect(toClaude?.route == "claudeAccount" && toClaude?.credential == apiKey
                && toClaude?.model == VoiceTuningSettings.defaultAuthoringModel)
        let toChatGPT = await AuthoringLanePlan.fallback(for: codexBoard, settings: settings(.claudeAccount),
                                                         accounts: accounts)
        #expect(toChatGPT?.model == VoiceTuningSettings.defaultChatGPTAuthoringModel && toChatGPT?.authorize != nil)
        #expect(await AuthoringLanePlan.fallback(for: nil, settings: settings(.claudeAccount), accounts: accounts) == nil)
        #expect(await AuthoringLanePlan.fallback(for: codexBoard, settings: settings(.claudeAccount),
                                                 accounts: FakeAccounts()) == nil)
    }

    @Test("memory route: a Codex board without an OpenAI key runs on the ChatGPT account, or not at all")
    @MainActor func memoryRoute() async {
        let none = await MemoryModelPlan.route(for: codexBoard, settings: settings(.claudeAccount),
                                               accounts: FakeAccounts())
        #expect(none == nil)
        let account = await MemoryModelPlan.route(for: codexBoard, settings: settings(.claudeAccount),
                                                  accounts: FakeAccounts(connected: true))
        #expect(account?.credential.kind == .chatGPTSubscription && account?.authorize != nil)
        let claude = await MemoryModelPlan.route(for: claudeBoard, settings: settings(.claudeAccount),
                                                 accounts: FakeAccounts(claudeCredential: apiKey))
        #expect(claude?.credential == apiKey && claude?.model == WorkingMemoryModelChoice.claudeOpusModel)
        let authoring = await MemoryModelPlan.route(for: claudeBoard,
                                                    settings: settings(.chatGPTAccount, memory: "custom-1"),
                                                    accounts: FakeAccounts())
        #expect(authoring?.credential.kind == .chatGPTSubscription && authoring?.model == "custom-1"
                && authoring?.authorize != nil)
    }

    @Test("repair route: a Claude board takes the Claude subscription, else the author's model")
    @MainActor func repairRoute() async {
        let setting = IslandRepairSetting()
        let withSubscription = await IslandRepairPlan.route(setting, board: claudeBoard,
                                                            accounts: FakeAccounts(subscription: oauth))
        guard case let .route(route) = withSubscription else {
            Issue.record("expected a route, got \(withSubscription)")
            return
        }
        #expect(route.route == "claudeAccount" && route.credential == oauth)
        let without = await IslandRepairPlan.route(setting, board: claudeBoard,
                                                   accounts: FakeAccounts(claudeCredential: apiKey))
        guard case .authorModel = without else {
            Issue.record("expected the author's model, got \(without)")
            return
        }
    }
}
