import Foundation
import Testing
@testable import Base
@testable import Stage

/// Board cf03ddb3: a walk was planned on an island the writer finished with no Loop.
@Suite(.serialized)
@MainActor
struct WalkWithNoLoopTests {

    /// Records what the walk asks the voice to say.
    @MainActor final class SaidVoice: LoopNarrationVoice {
        var lines: [String] = []
        func announceIslandFrames(_ captions: [String], owner: String, onFrame: @escaping @Sendable (Int) -> Void,
                                  onFinished: @escaping @Sendable () -> Void) async {}
        func speakIslandLine(_ spoken: String) async { lines.append(spoken) }
        func cancelAnnouncements(owner: String) async {}
        func waitForSpeechPause(owner: String) async {}
    }

    struct Rig {
        let boardID: UUID
        let island: String
        let narrator: LoopNarrator
        let voice: SaidVoice
    }

    /// A board with one island the writer finished: three prose sections, no Loop, as `answer-ec96a0cb` was.
    static func rig(written: Bool = true) -> Rig {
        let boardID = UUID()
        let island = "answer-noloop-\(UUID().uuidString.prefix(6).lowercased())"
        let coordinator = BoardCanvasCoordinator(
            boardID: boardID, sessionID: "s", events: [], appendEvent: { _ in }, narrationSink: { _ in },
            sendToPage: { _, _ in })
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        let text = """
        root = Card([header, eli5])
        header = CardHeader("Picture chooser PR #332", "Already on develop.")
        eli5 = Part("eli5", [Prose("A picture chooser picks the kind of picture to show.")])
        """
        _ = coordinator.mintIsland(id: island, type: "openui", title: "PR",
                                   document: IslandDocument(text: text, status: written ? .complete : .streaming,
                                                            source: .authored(jobID: UUID(), model: "m")),
                                   parentIslandID: nil)
        let narrator = LoopNarrator(registry: registry)
        let voice = SaidVoice()
        narrator.voice = voice
        return Rig(boardID: boardID, island: island, narrator: narrator, voice: voice)
    }

    @Test("a walk gives up once its island is written with no Loop, after the grace, not after 30 s")
    func writtenIslandWithNoLoopGivesUp() {
        let grace = LoopNarrator.writtenNoLoopGrace
        #expect(grace < 5)
        #expect(!LoopNarrator.givesUpWithNoLoop(writtenFor: nil, stillComing: { false }), "still being written")
        #expect(!LoopNarrator.givesUpWithNoLoop(writtenFor: grace - 0.5, stillComing: { false }),
                "a second revision may still land")
        #expect(LoopNarrator.givesUpWithNoLoop(writtenFor: grace, stillComing: { false }))
        #expect(!LoopNarrator.givesUpWithNoLoop(writtenFor: grace + 10, stillComing: { true }),
                "a deep run still writes the section")
    }

    @Test("a queued walk blocks a second walk of its island, not a walk of another")
    func queuedWalkBlocksOnlyItsOwnIsland() {
        let rig = Self.rig(written: false)
        rig.narrator.walk(boardID: rig.boardID, island: rig.island, anchor: "before-after") { nil }
        #expect(rig.narrator.blocksWalk(boardID: rig.boardID, island: rig.island))
        #expect(!rig.narrator.blocksWalk(boardID: rig.boardID, island: "answer-next-turn"))
        #expect(!rig.narrator.blocksWalk(boardID: UUID(), island: rig.island), "another board")
    }

    @Test("a reply cut for a walk is held once, by its island")
    func cutReplyHeldOnce() {
        let island = "answer-held-\(UUID().uuidString.prefix(6))"
        let turn = UUID()
        PresentationSkillRegistry.shared.holdWalkCutReply("Marmik narrowed its role.", walking: island, turn: turn)
        let held = PresentationSkillRegistry.shared.takeWalkCutReply(walking: island)
        #expect(held?.text == "Marmik narrowed its role.")
        #expect(held?.turn == turn)
        #expect(PresentationSkillRegistry.shared.takeWalkCutReply(walking: island) == nil, "taken once")
    }

    @Test("a held reply is current only for its turn and until the person speaks")
    func heldReplyCurrency() {
        let turn = UUID()
        let held = PresentationSkillRegistry.WalkCutReply(text: "x", turn: turn, at: Date(timeIntervalSince1970: 100))
        #expect(held.stillCurrent(latestTurn: turn, lastBargeIn: nil))
        #expect(held.stillCurrent(latestTurn: turn, lastBargeIn: Date(timeIntervalSince1970: 99)))
        #expect(!held.stillCurrent(latestTurn: turn, lastBargeIn: Date(timeIntervalSince1970: 101)))
        #expect(!held.stillCurrent(latestTurn: UUID(), lastBargeIn: nil), "a newer turn began")
    }

    @Test("a walk lookup stays out while the board has an open task, within its limits")
    func walkLookupInFlight() {
        let skills = PresentationSkillRegistry.shared
        let board = UUID()
        let sent = Date(timeIntervalSince1970: 1_000)
        skills.noteWalkLookup(board: board, subject: "board", now: sent)
        #expect(skills.walkLookupsWorking(board: board, openTasks: 0, now: sent.addingTimeInterval(5)) == ["board"],
                "inside the grace, before its task is listed")
        #expect(skills.walkLookupsWorking(board: board, openTasks: 1, now: sent.addingTimeInterval(120)) == ["board"])
        #expect(skills.walkLookupsWorking(board: board, openTasks: 0, now: sent.addingTimeInterval(120)).isEmpty,
                "its task closed")
        #expect(skills.walkLookupsWorking(board: board, openTasks: 1, now: sent.addingTimeInterval(130)).isEmpty,
                "forgotten once closed")
        skills.noteWalkLookup(board: board, subject: "board", now: sent)
        #expect(skills.walkLookupsWorking(
            board: board, openTasks: 1,
            now: sent.addingTimeInterval(PresentationSkillRegistry.deepRunTimeLimit + 1)).isEmpty, "too old")
        #expect(skills.walkLookupsWorking(board: UUID(), openTasks: 1, now: sent).isEmpty, "another board")
    }
}
