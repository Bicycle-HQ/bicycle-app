import Foundation
import Testing
import Base
import Compose
import RuntimeCore

/// Every shipped prompt matches Bicycle Cloud's copy byte for byte. `PROMPT_PARITY_WRITE=1` rewrites the server copies.
@Suite("PromptParity")
struct PromptParityTests {
    /// The checkout holding `saral-backend`, found upward from this file (it is also linked into BicycleCore).
    private static let repoRoot: URL = {
        var url = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: url.appendingPathComponent("saral-backend").path) {
            url.deleteLastPathComponent()
        }
        return url
    }()

    private static func shipped(_ id: PromptSource.ID) throws -> String {
        switch id {
        case .islandAuthor:
            let openUI = try String(contentsOf: repoRoot.appendingPathComponent(
                "Sources/CanvasMac/Resources/OpenUIIsland/system-prompt.txt"), encoding: .utf8)
            return AuthoringRunner.systemPrompt(openUIPrompt: openUI)
        case .islandFollowUps: return AuthoringFollowUps.instruction
        case .jevEarly: return PromptSource.questionsText(JevAnswers.earlyQuestions)
        case .jevExplain: return PromptSource.questionsText(JevAnswers.explainQuestions)
        case .jevPost: return PromptSource.questionsText(JevAnswers.postAnswerQuestions)
        }
    }

    @Test(arguments: PromptSource.ID.allCases)
    func serverCopyMatchesShipped(_ id: PromptSource.ID) throws {
        let local = try Self.shipped(id)
        let file = Self.repoRoot.appendingPathComponent("saral-backend/prompts/\(id.rawValue).\(id.fileExtension)")
        if ProcessInfo.processInfo.environment["PROMPT_PARITY_WRITE"] == "1" {
            try local.write(to: file, atomically: true, encoding: .utf8)
        }
        let server = try String(contentsOf: file, encoding: .utf8)
        #expect(server == local, "\(id.rawValue): server copy differs from the shipped prompt")
    }

    @Test func onlyBicycleCloudGetsAnID() throws {
        let text = try Self.shipped(.jevExplain)
        #expect(PromptSource.serverID(for: text, url: URL(string: BicycleGateway.baseURL + "/v1/systemone")) == .jevExplain)
        #expect(PromptSource.serverID(for: text, url: URL(string: "https://api.example.com/v1/systemone")) == nil)
        #expect(PromptSource.serverID(for: "a prompt nobody shipped", url: URL(string: BicycleGateway.baseURL)) == nil)
    }
}
