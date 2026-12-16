import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Stage
@testable import CanvasAssembly

// VOI-232: Decide's board and staging factory moved out of AppModel. One
// staging and one walk player per board, made on first use; nothing off a
// board.

private actor SilentSpeaker: Speaker {
    func say(_ utterance: Utterance, as kind: SpeechKind) async -> Heard {
        Heard(playbacks: [])
    }
}

@MainActor
@Suite("BoardStagingFactory")
struct BoardStagingFactoryTests {

    private func factory(speakers: SpeakerCount = SpeakerCount()) -> BoardStagingFactory {
        let registry = CanvasCoordinatorRegistry()
        return BoardStagingFactory(
            registry: registry, walkRegistry: WalkRegistry(), whiteboardProcess: WhiteboardProcessIntent(),
            boardContextProvider: BoardContextProvider(registry: registry),
            sources: AppBoardSnapshotSources(),
            speaker: { speakers.count += 1; return SilentSpeaker() },
            openTasks: { _ in [] })
    }

    @MainActor
    final class SpeakerCount { var count = 0 }

    @Test("off a board there is no staging and an empty snapshot")
    func offBoard() {
        let subject = factory()
        #expect(subject.planStaging(for: nil) is NoPlanStaging)
        #expect(subject.boardStateProvider(for: nil) is EmptyBoardStateProvider)
    }

    @Test("a board's staging is made once and kept")
    func stagingKept() throws {
        let subject = factory()
        let board = UUID()
        let first = try #require(subject.planStaging(for: board) as? AppPlanStaging)
        let second = try #require(subject.planStaging(for: board) as? AppPlanStaging)
        #expect(first === second)
        let other = try #require(subject.planStaging(for: UUID()) as? AppPlanStaging)
        #expect(other !== first)
    }

    @Test("a board's walk player is made once, with the voice's speaker read when it is made")
    func walkPlayerKept() {
        let speakers = SpeakerCount()
        let subject = factory(speakers: speakers)
        let board = UUID()
        #expect(subject.existingWalkPlayer(for: board) == nil)
        let player = subject.walkPlayer(for: board)
        #expect(subject.walkPlayer(for: board) === player)
        #expect(subject.existingWalkPlayer(for: board) === player)
        #expect(speakers.count == 1)
    }

    @Test("the walk players of every board but the one shown are the ones a board switch stops")
    func walkPlayersExcept() {
        let subject = factory()
        let shown = UUID(), left = UUID()
        let shownPlayer = subject.walkPlayer(for: shown)
        let leftPlayer = subject.walkPlayer(for: left)
        let stopped = subject.walkPlayers(except: shown)
        #expect(stopped.count == 1 && stopped.first === leftPlayer)
        #expect(!stopped.contains { $0 === shownPlayer })
        #expect(subject.walkPlayers(except: nil).count == 2)
    }
}
