import Foundation
import Testing
@testable import Base
@testable import Stage

private final class StillClock: DeltaCoalescerClock, @unchecked Sendable {
    func now() async -> TimeInterval { 0 }
    func scheduleFlush(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) async {}
}

@MainActor
private func makeBoard(events: [JournalEvent] = [],
                       appendEvent: @escaping (JournalEvent) -> Void = { _ in }) -> (BoardCanvasCoordinator, CanvasCoordinatorRegistry, UUID) {
    let boardID = UUID()
    let coordinator = BoardCanvasCoordinator(boardID: boardID, sessionID: "sess-c", events: events,
                                             appendEvent: appendEvent, narrationSink: { _ in },
                                             sendToPage: { _, _ in }, clock: StillClock())
    let registry = CanvasCoordinatorRegistry()
    registry.register(coordinator, for: boardID)
    return (coordinator, registry, boardID)
}

@MainActor
@Suite("Editable versions across relaunch")
struct EditableHistoryTests {
    @Test("versions and the current document come back from the journal's events")
    func versionsSurviveReplay() throws {
        var events: [JournalEvent] = []
        let (board, _, _) = makeBoard(appendEvent: { events.append($0) })
        let id = board.mintEditable(kind: .note, title: "N", cause: "test")
        let block = try #require(board.editableDocument(id)).blocks[1].id
        board.amendBlock(Address(surface: id, part: block), with: [EditableBlock(id: block, kind: .paragraph, markdown: "First.")], by: .localPerson, base: 1)
        board.amendBlock(Address(surface: id, part: block), with: [EditableBlock(id: block, kind: .paragraph, markdown: "Second.")], by: .agent("voice"), base: 2)
        _ = board.setMinimized(islandID: id, true)       // an update that is not a new version
        let (reopened, _, _) = makeBoard(events: events)
        #expect(reopened.editableDocument(id)?.block(block)?.markdown == "Second.")
        #expect(reopened.versions(id).map(\.version) == [1, 2, 3])
        #expect(reopened.undoChange(in: id, blockID: block) != nil)
        #expect(reopened.editableDocument(id)?.block(block)?.markdown == "First.")
    }

    @Test("after relaunch a second undo of the same block goes further back instead of redoing")
    func repeatedUndoAfterRelaunch() throws {
        var events: [JournalEvent] = []
        let (board, _, _) = makeBoard(appendEvent: { events.append($0) })
        let id = board.mintEditable(kind: .note, title: "N", cause: "test")
        let block = try #require(board.editableDocument(id)).blocks[1].id
        board.amendBlock(Address(surface: id, part: block), with: [EditableBlock(id: block, kind: .paragraph, markdown: "One.")], by: .localPerson, base: 1)
        board.amendBlock(Address(surface: id, part: block), with: [EditableBlock(id: block, kind: .paragraph, markdown: "Two.")], by: .agent("voice"), base: 2)
        #expect(board.undoChange(in: id, blockID: block)?.version == 3)
        #expect(board.editableDocument(id)?.version == 4)
        #expect(board.editableDocument(id)?.lastPatch?.undoes == 3)
        let (reopened, _, _) = makeBoard(events: events)
        #expect(reopened.undoChange(in: id, blockID: block)?.version == 2)
        #expect(reopened.editableDocument(id)?.block(block)?.markdown == "")
    }
}
