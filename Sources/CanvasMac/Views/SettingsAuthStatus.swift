import Base
import Runtime
import Work
import SwiftUI

enum RouteAuthState: Equatable {
    case satisfied(String)
    case missing(String)
    /// The ChatGPT check crosses an actor; claiming either state meanwhile would flicker "not connected".
    case checking
}

struct RouteAuthStatus: View {
    let state: RouteAuthState
    @Environment(SettingsRouter.self) private var router

    var body: some View {
        switch state {
        case .checking:
            HStack(spacing: Space.sm) {
                ProgressView().controlSize(.small)
                Text("Checking this account…")
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
            }
        case let .satisfied(text):
            Label(text, systemImage: "checkmark.circle.fill")
                .font(Typography.label)
                .foregroundStyle(Palette.success)
                .fixedSize(horizontal: false, vertical: true)
        case let .missing(text):
            HStack(alignment: .firstTextBaseline, spacing: Space.lg) {
                Label(text, systemImage: "exclamationmark.triangle.fill")
                    .font(Typography.label)
                    .foregroundStyle(Palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open Accounts") { router.openAccounts() }
                    .controlSize(.small)
            }
        }
    }
}

/// Every answer is a bit, never a credential, so no view holds a token.
enum RouteAuth {

    private static func envHolds(_ kinds: [VoiceCredential.Kind]) -> Bool {
        guard let kind = VoiceCredential.kindStored(in: VoiceCredential.machineWideFile) else {
            return false
        }
        return kinds.contains(kind)
    }

    /// `chatGPTConnected` is passed in: the account is an actor and a view body cannot await.
    static func voice(
        _ choice: VoiceModelChoice,
        chatGPTConnected: Bool?,
        sharesCardHost: Bool,
        endpointBaseURL: String = ""
    ) -> RouteAuthState {
        switch choice {
        case .claudeHaiku:
            return envHolds([.claudeOAuth, .anthropicAPIKey])
                ? .satisfied("Your Claude account is connected.")
                : .missing("No Claude token saved, so a spoken turn cannot start.")
        case .gpt41MiniAPI:
            return envHolds([.openAIAPIKey])
                ? .satisfied("An OpenAI API key is saved.")
                : .missing("No OpenAI API key saved, so this route cannot answer.")
        case .gpt54MiniChatGPT, .gpt56LunaChatGPT:
            guard let chatGPTConnected else { return .checking }
            return chatGPTConnected
                ? .satisfied("Your ChatGPT account is connected.")
                : .missing("ChatGPT is not connected, so this route cannot answer.")
        case .customEndpoint:
            if EndpointKey.resolve(for: .voice, sharing: sharesCardHost) == nil,
               CustomEndpoint.isLocal(base: endpointBaseURL) {
                return .satisfied("Runs on this Mac, so no key is needed.")
            }
            return EndpointKey.resolve(for: .voice, sharing: sharesCardHost) != nil
                ? .satisfied(sharesCardHost
                             ? "Spending the islands endpoint key, which is saved."
                             : "A key for this host is saved.")
                : .missing("No key saved for this endpoint, so a spoken turn cannot start.")
        case .cursorAgent:
            let installed = CursorRunner.defaultCandidateBinaries()
                .contains { FileManager.default.isExecutableFile(atPath: $0) }
            return installed
                ? .satisfied("cursor-agent is installed.")
                : .missing("cursor-agent was not found, so a spoken turn cannot start.")
        }
    }

    static func authoring(
        _ route: AuthoringRoute,
        chatGPTConnected: Bool?,
        endpointBaseURL: String = ""
    ) -> RouteAuthState {
        switch route {
        case .claudeAccount:
            return envHolds([.claudeOAuth, .anthropicAPIKey])
                ? .satisfied("Your Claude account is connected.")
                : .missing("No Claude token saved, so no island will be written.")
        case .chatGPTAccount:
            guard let chatGPTConnected else { return .checking }
            return chatGPTConnected
                ? .satisfied("Your ChatGPT account is connected.")
                : .missing("ChatGPT is not connected, so no island will be written.")
        case .customEndpoint:
            if !EndpointKey(lane: .authoring).isStored, CustomEndpoint.isLocal(base: endpointBaseURL) {
                return .satisfied("Runs on this Mac, so no key is needed.")
            }
            return EndpointKey(lane: .authoring).isStored
                ? .satisfied("A key for this host is saved.")
                : .missing("No key saved for this endpoint, so no island will be written.")
        }
    }
}
