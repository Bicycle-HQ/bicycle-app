import Foundation
import Testing
@testable import Base
@testable import Stage

private final class StillClock: DeltaCoalescerClock, @unchecked Sendable {
    func now() async -> TimeInterval { 0 }
    func scheduleFlush(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) async {}
}

@MainActor
private func makeBoard(sendToPage: @escaping IslandHostRegistry.SendToPage = { _, _ in }) -> (BoardCanvasCoordinator, CanvasCoordinatorRegistry, UUID) {
    let boardID = UUID()
    let coordinator = BoardCanvasCoordinator(
        boardID: boardID, sessionID: "sess-c", events: [],
        appendEvent: { _ in }, narrationSink: { _ in }, sendToPage: sendToPage, clock: StillClock())
    let registry = CanvasCoordinatorRegistry()
    registry.register(coordinator, for: boardID)
    return (coordinator, registry, boardID)
}

/// Answers `reply`. With a gate, it first tells `entered` it has been called, then waits for the gate.
private struct ScriptedComposer: BlockEditComposing {
    let reply: String?
    var entered: AsyncStream<Void>.Continuation? = nil
    var gate: AsyncStream<Void>? = nil
    func compose(_ input: BlockEditInput) async -> String? {
        entered?.yield()
        if let gate { for await _ in gate { break } }
        return reply
    }
}

@MainActor
@Suite("Editable document editor", .timeLimit(.minutes(1)))
struct EditableDocumentEditorTests {
    private func setup(_ composer: some BlockEditComposing) throws -> (BoardCanvasCoordinator, EditableDocumentEditor, SurfaceID, String) {
        let (board, _, _) = makeBoard()
        let id = board.mintEditable(kind: .brief, title: "T", cause: "test")
        let context = try #require(board.editableDocument(id)).blocks[3].id
        board.amendBlock(Address(surface: id, part: context),
                         with: [EditableBlock(id: context, kind: .paragraph, markdown: "Boards save through the journal today.")],
                         by: .localPerson, base: 1)
        let editor = EditableDocumentEditor(coordinator: { board }, composer: composer,
                                            context: { ([], []) }, model: "voice")
        return (board, editor, id, context)
    }

    @Test("a live page receives pending words before cleanup and settles without a store amend", arguments: [true, false])
    func livePageDictation(cleanupSucceeds: Bool) async throws {
        var sent: [IslandOutbound] = []
        let (board, _, _) = makeBoard(sendToPage: { _, message in sent.append(message) })
        let id = board.mintEditable(kind: .note, title: "N", cause: "test")
        let doc = try #require(board.editableDocument(id))
        let block = doc.blocks[1].id
        board.host(for: id).handle(inbound: .unknown(type: "ready", raw: Data(#"{"type":"ready"}"#.utf8)))
        sent = []
        let (gate, open) = AsyncStream<Void>.makeStream()
        let (enteredStream, entered) = AsyncStream<Void>.makeStream()
        let editor = EditableDocumentEditor(coordinator: { board },
            composer: ScriptedComposer(reply: cleanupSucceeds ? "Clean words." : nil, entered: entered, gate: gate),
            context: { ([], []) }, model: "voice")
        let task = Task { await editor.edit(Address(surface: id, part: block), words: "raw words", mode: .dictate, atCaret: true) }
        for await _ in enteredStream { break }
        let pendingIDs = sent.compactMap { message -> String? in
            if case let .insertPending(pendingID, blockID, text, atCaret) = message {
                #expect(blockID == block && text == "raw words" && atCaret)
                return pendingID
            }
            return nil
        }
        let pendingID = try #require(pendingIDs.first)
        #expect(pendingIDs.count == 1)
        #expect(sent.count == 1)
        open.yield(); open.finish()
        #expect(await task.value)
        #expect(sent.count == 2)
        if case let .settlePending(id, text) = sent.last {
            #expect(id == pendingID)
            #expect(text == (cleanupSucceeds ? "Clean words." : nil))
        } else { Issue.record("Expected settlement of the original pending span") }
        #expect(board.editableDocument(id)?.version == doc.version)
    }

    @Test("closing or reopening the page during cleanup preserves the words", arguments: [0, 1, 2])
    func pageChangesDuringCleanup(pageChange: Int) async throws {
        let (board, _, _) = makeBoard()
        let id = board.mintEditable(kind: .note, title: "N", cause: "test")
        let block = try #require(board.editableDocument(id)).blocks[1].id
        _ = board.host(for: id)
        let (gate, open) = AsyncStream<Void>.makeStream()
        let (enteredStream, entered) = AsyncStream<Void>.makeStream()
        let editor = EditableDocumentEditor(coordinator: { board },
            composer: ScriptedComposer(reply: nil, entered: entered, gate: gate),
            context: { ([], []) }, model: "voice")
        let task = Task { await editor.edit(Address(surface: id, part: block), words: "raw words", mode: .dictate, atCaret: true) }
        for await _ in enteredStream { break }
        if pageChange == 2 {
            board.host(for: id).reset()
        } else {
            board.hosts.remove(islandID: id)
            if pageChange == 1 { _ = board.host(for: id) }
        }
        open.yield(); open.finish()
        #expect(await task.value)
        #expect(board.editableDocument(id)?.block(block)?.markdown == "raw words")
    }

    @Test("an instruct rewrite changes only its block")
    func onlyAddressedBlockChanges() async throws {
        let (board, editor, id, context) = try setup(ScriptedComposer(reply: "- Saves are local."))
        let before = try #require(board.editableDocument(id)).blocks
        #expect(await editor.edit(Address(surface: id, part: context), words: "make this a list", mode: .instruct, atCaret: false))
        let after = try #require(board.editableDocument(id)).blocks
        #expect(after.first { $0.id == context }?.markdown == "- Saves are local.")
        #expect(after.first { $0.id == context }?.kind == .list)
        for old in before where old.id != context { #expect(after.first { $0.id == old.id } == old) }
        #expect(board.editableDocument(id)?.lastPatch?.by == .agent("voice"))
    }

    @Test("a rewrite landing on a newer revision appends what was typed meanwhile")
    func rewriteLandsOnNewerRevision() async throws {
        let (gate, open) = AsyncStream<Void>.makeStream()
        let (enteredStream, entered) = AsyncStream<Void>.makeStream()
        let (board, editor, id, context) = try setup(ScriptedComposer(reply: "Saves are local.", entered: entered, gate: gate))
        let task = Task { await editor.edit(Address(surface: id, part: context), words: "make this shorter", mode: .instruct, atCaret: false) }
        for await _ in enteredStream { break }          // the composer has been called with base version 2
        var typed = try #require(board.editableDocument(id)).blocks
        let i = try #require(typed.firstIndex { $0.id == context })
        typed[i].markdown = "Boards save through the journal today. Keep the journal format."
        board.saveFromPage(id, base: 2, blocks: typed, changed: [context], reason: .typing)
        open.yield(); open.finish()
        #expect(await task.value)
        #expect(board.editableDocument(id)?.block(context)?.markdown == "Saves are local. Keep the journal format.")
    }

    @Test("a dictation appends cleaned words to the block's end when there is no caret")
    func dictate() async throws {
        let (board, editor, id, context) = try setup(ScriptedComposer(reply: "The newest edit wins."))
        #expect(await editor.edit(Address(surface: id, part: context), words: "the newest edit wins", mode: .dictate, atCaret: false))
        #expect(board.editableDocument(id)?.block(context)?.markdown == "Boards save through the journal today. The newest edit wins.")
    }

    @Test("a failed cleanup keeps the raw words")
    func cleanupFails() async throws {
        let (board, editor, id, context) = try setup(ScriptedComposer(reply: nil))
        _ = await editor.edit(Address(surface: id, part: context), words: "raw words", mode: .dictate, atCaret: false)
        #expect(board.editableDocument(id)?.block(context)?.markdown.hasSuffix("raw words") == true)
    }
}
