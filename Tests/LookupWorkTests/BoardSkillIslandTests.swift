import Foundation
import Testing
@testable import Base

/// Board 704797c3 (2026-11-10): the architecture island opened, then the
/// deep run's start (`setBoardContext`) rebuilt the board's skill context
/// without the island, so the next question opened a second island and a
/// second deep run. The board keeps the island its skill wrote.
@Suite(.serialized)
struct BoardSkillIslandTests {

    init() {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/PresentationSkills", isDirectory: true)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("no-home-\(UUID().uuidString)")
        PresentationSkillRegistry.shared.loadAtLaunch(builtInRoot: root, home: home)
    }

    var registry: PresentationSkillRegistry { .shared }

    @Test("an island remembered before the board has a context survives the deep run's setBoardContext")
    func islandBeforeContextSurvives() throws {
        let board = UUID()
        let skill = try #require(registry.skill("architecture"))
        registry.rememberIsland("answer-arch", skill: skill.id, board: board)
        registry.setBoardContext(skill, plan: nil, board: board)
        #expect(registry.boardContext(board)?.islandID == "answer-arch")
    }

    @Test("a context reset for the same skill keeps its island")
    func sameSkillResetKeepsIsland() throws {
        let board = UUID()
        let skill = try #require(registry.skill("architecture"))
        registry.setBoardContext(skill, plan: nil, board: board)
        registry.rememberIsland("answer-arch", skill: skill.id, board: board)
        registry.setBoardContext(skill, plan: nil, board: board)
        #expect(registry.boardContext(board)?.islandID == "answer-arch")
    }

    @Test("a different skill does not inherit the island")
    func otherSkillStartsFresh() throws {
        let board = UUID()
        let architecture = try #require(registry.skill("architecture"))
        let read = try #require(registry.skill("read"))
        registry.rememberIsland("answer-arch", skill: architecture.id, board: board)
        registry.setBoardContext(read, plan: nil, board: board)
        #expect(registry.boardContext(board)?.islandID == nil)
    }
}
