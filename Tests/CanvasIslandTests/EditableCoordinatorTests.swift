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
                       appendEvent: @escaping (JournalEvent) -> Void = { _ in },
                       sendToPage: @escaping IslandHostRegistry.SendToPage = { _, _ in })
    -> (BoardCanvasCoordinator, CanvasCoordinatorRegistry, UUID) {
    let boardID = UUID()
    let coordinator = BoardCanvasCoordinator(boardID: boardID, sessionID: "sess-c", events: events,
                                             appendEvent: appendEvent, narrationSink: { _ in },
                                             sendToPage: sendToPage, clock: StillClock())
    let registry = CanvasCoordinatorRegistry()
    registry.register(coordinator, for: boardID)
    return (coordinator, registry, boardID)
}

/// What the coordinator sent to document pages, in order.
@MainActor
private final class PageLog {
    var sent: [IslandOutbound] = []
}

/// Brings up the island's page: a host that has said `ready`.
@MainActor
private func openPage(_ board: BoardCanvasCoordinator, _ id: SurfaceID) {
    board.host(for: id).handle(inbound: .unknown(type: "ready", raw: Data(#"{"type":"ready"}"#.utf8)))
}

@MainActor
@Suite("Editable component on the board coordinator")
struct EditableCoordinatorTests {
    @Test("minting a brief seeds its sections in one journaled create and takes writing focus")
    func mint() {
        var events: [JournalEvent] = []
        let (board, _, _) = makeBoard(appendEvent: { events.append($0) })
        let atOpen = events.count     // the board's default islands, minted at open
        let id = board.mintEditable(kind: .brief, title: "Offline sync", cause: "test")
        let doc = board.editableDocument(id)
        #expect(doc?.blocks.map(\.markdown) == ["## Task", "", "## Context", "", "## Done when", ""])
        #expect(doc?.version == 1)
        #expect(board.writingFocus == id)
        #expect(events.count == atOpen + 1)
    }

    @Test("amendBlock changes one block, bumps the version, marks it and records the patch")
    func amend() throws {
        let (board, _, _) = makeBoard()
        let id = board.mintEditable(kind: .brief, title: "T", cause: "test")
        let context = try #require(board.editableDocument(id)).blocks[3].id
        let before = try #require(board.editableDocument(id)).blocks
        let version = board.amendBlock(Address(surface: id, part: context),
                                       with: [EditableBlock(id: context, kind: .paragraph, markdown: "Newest edit wins.")],
                                       by: .agent("voice"), base: 1)
        let after = try #require(board.editableDocument(id))
        #expect(version == 2 && after.version == 2)
        #expect(after.markedBlockIDs == [context])
        #expect(after.lastEditedBlockID == context)
        #expect(after.lastPatch == Patch(address: Address(surface: id, part: context), by: .agent("voice"), base: 1))
        for (old, new) in zip(before, after.blocks) where old.id != context { #expect(old == new) }
    }

    @Test("a page save by the person is a version with a person patch")
    func pageSave() throws {
        let (board, _, _) = makeBoard()
        let id = board.mintEditable(kind: .note, title: "N", cause: "test")
        var blocks = try #require(board.editableDocument(id)).blocks
        blocks[1].markdown = "Typed."
        board.saveFromPage(id, base: 1, blocks: blocks, changed: [blocks[1].id], reason: .typing)
        #expect(board.editableDocument(id)?.version == 2)
        #expect(board.editableDocument(id)?.lastPatch?.by == .localPerson)
    }

    @Test("undo puts the block back to its text before the newest change and reports it")
    func undo() throws {
        let (board, _, _) = makeBoard()
        let id = board.mintEditable(kind: .note, title: "N", cause: "test")
        let block = try #require(board.editableDocument(id)).blocks[1].id
        var reported: (SurfaceID, Int)?
        board.onChangeUndone = { surface, _, version in reported = (surface, version) }
        board.amendBlock(Address(surface: id, part: block), with: [EditableBlock(id: block, kind: .paragraph, markdown: "One.")], by: .localPerson, base: 1)
        board.amendBlock(Address(surface: id, part: block), with: [EditableBlock(id: block, kind: .paragraph, markdown: "Two.")], by: .agent("voice"), base: 2)
        let undone = board.undoChange(in: id, blockID: nil)
        #expect(undone?.version == 3)
        #expect(board.editableDocument(id)?.block(block)?.markdown == "One.")
        #expect(reported?.0 == id && reported?.1 == 3)
    }

    @Test("Esc ends writing focus; minting another moves it")
    func focus() {
        let (board, _, _) = makeBoard()
        _ = board.mintEditable(kind: .note, title: "A", cause: "test")
        let b = board.mintEditable(kind: .note, title: "B", cause: "test")
        #expect(board.writingFocus == b)
        board.handleDocumentInbound(islandID: b, .docEscape)
        #expect(board.writingFocus == nil)
    }

    // Fix round 1.

    @Test("undo of a deleted first block reloads the page with the block, not applyBlock(insertAfter: nil)")
    func undoDeletedFirstBlockReloads() throws {
        let log = PageLog()
        let (board, _, _) = makeBoard(sendToPage: { _, message in log.sent.append(message) })
        let id = board.mintEditable(kind: .note, title: "N", cause: "test")
        openPage(board, id)
        let blocks = try #require(board.editableDocument(id)).blocks
        let first = blocks[0]
        board.saveFromPage(id, base: 1, blocks: Array(blocks.dropFirst()), changed: [first.id], reason: .structure)
        log.sent.removeAll()
        #expect(board.undoChange(in: id, blockID: first.id) != nil)
        #expect(board.editableDocument(id)?.blocks.first == first)
        let loads = log.sent.compactMap { message -> DocumentLoad? in
            if case .loadDocument(let load) = message { return load }
            return nil
        }
        #expect(loads.last?.blocks.map(\.id).contains(first.id) == true)
        let replaced = log.sent.contains { message in
            if case .applyBlock(_, let block, nil, _, _, _) = message { return block.id == first.id }
            return false
        }
        #expect(!replaced)
    }

    @Test("moving the caret to another block clears the marks; the marked block itself keeps them")
    func caretMoveClearsMarks() throws {
        let (board, _, _) = makeBoard()
        let id = board.mintEditable(kind: .brief, title: "T", cause: "test")
        let blocks = try #require(board.editableDocument(id)).blocks
        let context = blocks[3].id
        board.amendBlock(Address(surface: id, part: context),
                         with: [EditableBlock(id: context, kind: .paragraph, markdown: "Marked.")],
                         by: .agent("voice"), base: 1)
        board.handleDocumentInbound(islandID: id, .docCaret(blockID: context, selectedText: nil))
        #expect(board.editableDocument(id)?.markedBlockIDs == [context])
        board.handleDocumentInbound(islandID: id, .docCaret(blockID: blocks[1].id, selectedText: nil))
        #expect(board.editableDocument(id)?.markedBlockIDs == [])
    }

    @Test("ending writing focus clears the marks")
    func focusEndClearsMarks() throws {
        let (board, _, _) = makeBoard()
        let id = board.mintEditable(kind: .brief, title: "T", cause: "test")
        let context = try #require(board.editableDocument(id)).blocks[3].id
        board.amendBlock(Address(surface: id, part: context),
                         with: [EditableBlock(id: context, kind: .paragraph, markdown: "Marked.")],
                         by: .agent("voice"), base: 1)
        #expect(board.editableDocument(id)?.markedBlockIDs == [context])
        board.setWritingFocus(nil)
        #expect(board.editableDocument(id)?.markedBlockIDs == [])
    }

    @Test("a page save that changed several blocks records a whole-document patch")
    func multiBlockSaveIsWholeDocument() throws {
        let (board, _, _) = makeBoard()
        let id = board.mintEditable(kind: .brief, title: "T", cause: "test")
        var blocks = try #require(board.editableDocument(id)).blocks
        blocks[1].markdown = "Task text."
        blocks[3].markdown = "Context text."
        board.saveFromPage(id, base: 1, blocks: blocks, changed: [blocks[1].id, blocks[3].id], reason: .typing)
        let doc = try #require(board.editableDocument(id))
        #expect(doc.version == 2)
        #expect(doc.lastPatch?.address == Address(surface: id, part: nil))
        #expect(doc.lastEditedBlockID == blocks[3].id)
    }

    @Test("a split that drops the original block id removes that block on the page")
    func splitDroppingIDRemovesBlock() throws {
        let log = PageLog()
        let (board, _, _) = makeBoard(sendToPage: { _, message in log.sent.append(message) })
        let id = board.mintEditable(kind: .brief, title: "T", cause: "test")
        openPage(board, id)
        let context = try #require(board.editableDocument(id)).blocks[3].id
        log.sent.removeAll()
        let version = board.amendBlock(Address(surface: id, part: context),
                                       with: [EditableBlock(id: "b-aaaaaaaa", kind: .paragraph, markdown: "One."),
                                              EditableBlock(id: "b-bbbbbbbb", kind: .paragraph, markdown: "Two.")],
                                       by: .agent("voice"), base: 1)
        #expect(version == 2)
        #expect(board.editableDocument(id)?.block(context) == nil)
        #expect(log.sent.contains(.removeBlock(version: 2, blockID: context)))
    }

    @Test("deleting the focused island ends writing focus")
    func deletingFocusedIslandEndsFocus() {
        let (board, _, _) = makeBoard()
        let id = board.mintEditable(kind: .note, title: "N", cause: "test")
        #expect(board.writingFocus == id)
        _ = board.removeIsland(islandID: id)
        #expect(board.writingFocus == nil)
    }
}
