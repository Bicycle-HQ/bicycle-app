import Foundation
import Testing
@testable import Base
@testable import Stage

private final class StillClock: DeltaCoalescerClock, @unchecked Sendable {
    func now() async -> TimeInterval { 0 }
    func scheduleFlush(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) async {}
}

@MainActor
private func makeBoard() -> (BoardCanvasCoordinator, CanvasCoordinatorRegistry, UUID) {
    let boardID = UUID()
    let coordinator = BoardCanvasCoordinator(
        boardID: boardID, sessionID: "sess-c", events: [],
        appendEvent: { _ in }, narrationSink: { _ in }, sendToPage: { _, _ in }, clock: StillClock())
    let registry = CanvasCoordinatorRegistry()
    registry.register(coordinator, for: boardID)
    return (coordinator, registry, boardID)
}

private func plan(_ intent: Decide.Intent, actions: [Decide.Action] = [], walk: Walk? = nil,
                  version: Int = 1) -> Decide.TurnPlan {
    Decide.TurnPlan(intent: intent, pieces: [], placement: .none, voiceBudget: .short, actions: actions,
                    walk: walk, source: .final, version: version, actor: .localPerson)
}

@MainActor
@Suite("Staging a voice edit", .timeLimit(.minutes(1)))
struct EditableStagingTests {
    @Test("dictation without an installed composer keeps the raw words")
    func noComposerKeepsWords() async throws {
        let (board, registry, boardID) = makeBoard()
        let id = board.mintEditable(kind: .note, title: "N", cause: "test")
        let block = try #require(board.editableDocument(id)).blocks[1].id
        let address = Address(surface: id, part: block)
        let staging = AppPlanStaging(boardID: boardID, registry: registry, walks: WalkStore())
        var p = plan(.edit(address, .dictate), actions: [.amend(address)])
        p.editWords = "keep these raw words"
        #expect(await staging.stage(p) == [.amend(address)])
        for _ in 0..<1000 {
            if board.editableDocument(id)?.block(block)?.markdown == p.editWords { break }
            await Task.yield()
        }
        #expect(board.editableDocument(id)?.block(block)?.markdown == p.editWords)
    }

    @Test("staging returns the amend at once, before the composer answers")
    func speaksFirst() async throws {
        let (board, registry, boardID) = makeBoard()
        let id = board.mintEditable(kind: .note, title: "N", cause: "test")
        let block = try #require(board.editableDocument(id)).blocks[1].id
        let (gate, open) = AsyncStream<Void>.makeStream()
        let editor = EditableDocumentEditor(coordinator: { board }, composer: GatedComposer(gate: gate, reply: "Done text."),
                                            context: { ([], []) }, model: "voice")
        let staging = AppPlanStaging(boardID: boardID, registry: registry, walks: WalkStore(), documents: editor)
        var p = plan(.edit(Address(surface: id, part: block), .instruct), actions: [.amend(Address(surface: id, part: block))])
        p.editWords = "make it a list"
        let ran = await staging.stage(p)                    // must return while the gate is still closed
        #expect(ran == [.amend(Address(surface: id, part: block))])
        #expect(board.editableDocument(id)?.block(block)?.markdown == "")
        open.yield(); open.finish()
    }
}
private struct GatedComposer: BlockEditComposing {
    let gate: AsyncStream<Void>; let reply: String
    func compose(_ input: BlockEditInput) async -> String? { for await _ in gate { break }; return reply }
}
