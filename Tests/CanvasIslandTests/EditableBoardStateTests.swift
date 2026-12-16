import CoreGraphics
import Foundation
import Testing
@testable import Base
@testable import Stage
@testable import CanvasAssembly

// Task 6: on-screen editable documents, the caret, the highlight and writing
// focus in the board state `Decide.plan` reads.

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

@MainActor
private func provider(_ registry: CanvasCoordinatorRegistry, _ boardID: UUID) -> AppBoardStateProvider {
    AppBoardStateProvider(boardID: boardID, registry: registry, walks: WalkStore())
}

@MainActor
@Suite("Editable components in the board state")
struct EditableBoardStateTests {
    @Test("an on-screen brief is listed with its parts, and focus makes it the edit target")
    func listed() async throws {
        let (board, registry, boardID) = makeBoard()
        let id = board.mintEditable(kind: .brief, title: "Offline sync", cause: "test")
        let state = await provider(registry, boardID).boardState()
        let surface = try #require(state.editables.first)
        #expect(surface.surface == id && surface.kindID == "brief" && surface.sendable && !surface.sent)
        #expect(surface.blocks.map(\.label) == ["Task: (empty)", "Context: (empty)", "Done when: (empty)"])
        #expect(state.writingFocus == id)
        #expect(state.editTarget?.surface == id)
    }

    @Test("writing focus reaches the context mirror, and the focused document is listed first")
    func focusFirst() async throws {
        let (board, registry, boardID) = makeBoard()
        let first = board.mintEditable(kind: .note, title: "A", cause: "test")
        let second = board.mintEditable(kind: .note, title: "B", cause: "test")
        board.setWritingFocus(first)
        #expect(board.contextMirror.editingSurfaceID == first)
        let state = await provider(registry, boardID).boardState()
        #expect(state.editables.map(\.surface) == [first, second])
    }

    @Test("a caret message fills board.caret; selected text fills the highlight")
    func caretAndHighlight() async throws {
        let (board, registry, boardID) = makeBoard()
        let id = board.mintEditable(kind: .note, title: "N", cause: "test")
        let block = try #require(board.editableDocument(id)).blocks[1].id
        board.handleDocumentInbound(islandID: id, .docCaret(blockID: block, selectedText: nil))
        #expect(await provider(registry, boardID).boardState().caret == Address(surface: id, part: block))
        board.handleDocumentInbound(islandID: id, .docCaret(blockID: block, selectedText: "8 GB Mac"))
        let state = await provider(registry, boardID).boardState()
        #expect(state.highlight == Address(surface: id, part: block) && state.highlightText == "8 GB Mac")
    }

    @Test("a document island's place label names its kind and title")
    func label() async {
        let (board, registry, boardID) = makeBoard()
        _ = board.mintEditable(kind: .brief, title: "Offline sync", cause: "test")
        let labels = await provider(registry, boardID).boardState().places.map(\.label)
        #expect(labels.contains("Brief: Offline sync"))
    }
}
