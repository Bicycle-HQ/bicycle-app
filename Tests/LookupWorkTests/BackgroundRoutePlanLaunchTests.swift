import Foundation
import Testing
@testable import Base
@testable import Work

@Suite("BackgroundRoutePlan.launchable")
struct BackgroundRoutePlanLaunchTests {
    private let codexChoice = DispatchChoice(model: "gpt-6-sol", effort: .modelDefault,
                                             permissionMode: .auto, codexSandbox: .workspaceWrite)
    private let claudeChoice = DispatchChoice(model: "claude-opus-5-5", effort: .modelDefault,
                                              permissionMode: .auto, codexSandbox: .workspaceWrite)
    private let chatGPT = RouteLaunchCheck.Facts(installed: true, signedIn: true,
                                                 models: ["gpt-5.5", "gpt-5.4-mini"], account: "chatgpt")

    @Test("unknown facts never block a run")
    func unknownLaunches() {
        #expect(BackgroundRoutePlan.launchable(verb: .codex, choice: codexChoice, named: false, board: nil,
                                        facts: { _ in .init() }) == .route(.codex, codexChoice, line: nil))
    }

    @Test("a listed model launches")
    func listedLaunches() {
        var choice = codexChoice
        choice.model = "gpt-5.5"
        #expect(BackgroundRoutePlan.launchable(verb: .codex, choice: choice, named: false, board: nil, facts: { _ in chatGPT }) == .route(.codex, choice, line: nil))
    }

    @Test("2026-12-06 repro: a saved gpt-6-sol on a ChatGPT Codex with a Claude board moves to Claude out loud")
    func unlistedFallsBackToBoard() {
        let decision = BackgroundRoutePlan.launchable(
            verb: .codex, choice: codexChoice, named: false, board: (.claude, claudeChoice),
            facts: { $0 == .codex ? chatGPT : .init(installed: true, signedIn: true) })
        #expect(decision == .route(
            .claude, claudeChoice, line: "Codex can't run gpt-6-sol on your ChatGPT account, so I'll use Claude."))
    }

    @Test("with no board to fall back to, it asks for a model")
    func unlistedAsks() {
        #expect(BackgroundRoutePlan.launchable(verb: .codex, choice: codexChoice, named: false, board: nil, facts: { _ in chatGPT })
                == .ask("Codex can't run gpt-6-sol on your ChatGPT account. Which model should I use?"))
    }

    @Test("a board on the same failing route is no fallback; it asks")
    func sameRouteBoardAsks() {
        let decision = BackgroundRoutePlan.launchable(verb: .codex, choice: codexChoice, named: false, board: (.codex, codexChoice),
                                               facts: { _ in chatGPT })
        guard case .ask = decision else { Issue.record("expected ask, got \(decision)"); return }
    }

    @Test("a board that also cannot launch is no fallback; it asks")
    func failingBoardAsks() {
        let decision = BackgroundRoutePlan.launchable(
            verb: .codex, choice: codexChoice, named: false, board: (.claude, claudeChoice),
            facts: { $0 == .codex ? chatGPT : .init(installed: false) })
        guard case .ask = decision else { Issue.record("expected ask, got \(decision)"); return }
    }

    @Test("not installed and not signed in ask for another agent")
    func missingCLI() {
        #expect(BackgroundRoutePlan.launchable(verb: .codex, choice: codexChoice, named: false, board: nil,
                                        facts: { _ in .init(installed: false) })
                == .ask("Codex isn't installed on this Mac. Which agent should I use instead?"))
        #expect(BackgroundRoutePlan.launchable(verb: .codex, choice: codexChoice, named: false, board: nil,
                                        facts: { _ in .init(installed: true, signedIn: false) })
                == .ask("Codex isn't signed in. Which agent should I use instead?"))
    }
}
