import Foundation
import Testing
import Base
import Stage
import CanvasAssembly
@testable import JournalKit

// A reply in Chat mode shows chips for the islands it mentioned or created, carried on its transcript entry.

@Suite("Reply island chips")
struct ReplyIslandChipsTests {
    private static func row(_ key: String, _ surface: String, _ part: String) -> CueTable.Row {
        CueTable.Row(key: key, address: Address(surface: surface, part: part), label: "Callout \"Zq\(key)\"")
    }

    private static func run(_ processor: CueProcessor, table: CueTable, text: String) async {
        let push = Push { _, _ in }
        for frame: any Frame in [CueTableFrame(table: table), LLMResponseStartFrame(), LLMTextFrame(delta: text),
                                 LLMResponseEndFrame(stopReason: nil)] {
            _ = await processor.process(frame, push: push)
        }
    }

    @Test("resolved island cue markers put island ids on the reply, first mention first, once each")
    func mentions() async throws {
        let journal = try Journal.inMemory()
        let scope = ConversationScope.board(id: UUID(), sessionID: "voice")
        let store = ConversationResume(summary: nil, turns: []).history(ledger: journal, scope: scope)
        let processor = CueProcessor(onIslandMention: { await store.noteIslandMention($0) }, trace: { _ in })

        await store.appendUser("What changed?")
        let islands = CueTable(rows: [Self.row("a", "island-A", "f1"), Self.row("b", "island-B", "f2"),
                                      Self.row("a2", "island-A", "f3")], surface: .island)
        await Self.run(processor, table: islands,
                       text: "First ⟨hl:b⟩this one, then ⟨hl:a⟩that one, ⟨hl:a2⟩again, and ⟨hl:b⟩here.")
        await store.appendAssistant("First this one, then that one, again, and here.")
        #expect(try journal.transcript(scope).last?.islandIDs == ["island-B", "island-A"])

        await store.appendUser("And the drawing?")
        let whiteboard = CueTable(rows: [Self.row("e1", "wb-1", "e1")], surface: .whiteboard)
        await Self.run(processor, table: whiteboard, text: "Look ⟨hl:e1⟩here.")
        await store.appendAssistant("Look here.")
        #expect(try journal.transcript(scope).last?.islandIDs == [])
    }

    @Test("an island created in the turn puts its id on that turn's reply")
    func created() throws {
        let journal = try Journal.inMemory()
        let boardID = UUID()
        let scope = ConversationScope.board(id: boardID, sessionID: "voice")
        try journal.recordTurn(scope, speaker: .user, text: "Draw the retry flow.")
        let json = #"{"id":"isl-new","kind":"island","x":0,"y":0,"width":400,"height":300,"label":"Retry flow","revision":1,"author":"model"}"#
        _ = try journal.append(JournalEvent(sessionID: scope.sessionID, boardID: boardID, kind: .canvasObjectCreated(
            CanvasEventPayload(objectID: "isl-new", objectJSON: json, revision: 1, author: "model"))))
        try journal.recordTurn(scope, speaker: .canvas, text: "I drew the flow.")

        let entries = try journal.transcript(scope)
        #expect(entries.last?.kind == .turn(speaker: .canvas, text: "I drew the flow."))
        #expect(entries.last?.islandIDs == ["isl-new"])
    }

    @Test("a turn written before the field existed decodes with no islands")
    func oldTurnDecodes() throws {
        let old = Data(#"{"turn":{"speaker":"canvas","text":"Hello."}}"#.utf8)
        let kind = try JSONDecoder().decode(JournalEvent.Kind.self, from: old)
        #expect(kind == .turn(speaker: .canvas, text: "Hello.", islands: nil))

        let journal = try Journal.inMemory()
        let scope = ConversationScope.board(id: UUID(), sessionID: "voice")
        try journal.recordTurn(scope, speaker: .canvas, text: "Hello.")
        #expect(try journal.transcript(scope).last?.islandIDs == [])
    }
}
