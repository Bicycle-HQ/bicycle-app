import Foundation
import Testing
import Base
import AssemblyCore

@Suite("BoardCopy")
struct BoardCopyTests {
    static let board = UUID()
    static let job = UUID()
    static let run = UUID()

    static func source() throws -> (BoardSnapshot, [JournalEvent]) {
        let island = CanvasObject(id: "island-a", kind: .island, frame: BoardRect(x: 0, y: 0, width: 400, height: 300),
                                  label: "Heap", author: .model, island: .init(minimized: false, islandType: "openui"))
        let note = CanvasObject(id: "note-\(UUID().uuidString.lowercased())", kind: .note,
                                frame: BoardRect(x: 500, y: 0, width: 100, height: 100), author: .user)
        let edge = CanvasObject(id: "edge-1", kind: .edge, frame: BoardRect(x: 0, y: 0, width: 0, height: 0),
                                author: .user, edge: .init(from: "island-a#block-2", to: note.id))
        let json = String(decoding: try JSONEncoder().encode(island), as: UTF8.self)
        let ledger = [
            JournalEvent(id: 7, sessionID: "s", boardID: board,
                         kind: .canvasObjectCreated(CanvasEventPayload(objectID: island.id, objectJSON: json,
                                                                       revision: 1, author: "model"))),
            JournalEvent(id: 8, sessionID: "s", boardID: board, kind: .lookupDelivered(runID: run)),
        ]
        let snapshot = BoardSnapshot(boardID: board, title: "Heaps", revision: 9, updatedAt: "t",
                                     objects: [island, note, edge])
        return (snapshot, ledger)
    }

    static func encoded(_ value: some Encodable) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self).lowercased()
    }

    @Test("every UUID and object id in the copy is new; title stays; revision is 1")
    func everyIDIsNew() throws {
        let (snapshot, ledger) = try Self.source()
        let newID = UUID()
        let (copy, events) = BoardCopy.copy(snapshot: snapshot, ledger: ledger, to: newID)

        #expect(copy.boardID == newID && copy.title == "Heaps" && copy.revision == 1)
        let oldIDs = Set(snapshot.objects.map(\.id))
        #expect(copy.objects.count == 3)
        #expect(copy.objects.allSatisfy { !oldIDs.contains($0.id) })
        #expect(events.allSatisfy { $0.boardID == newID && $0.id == nil })
        let text = try Self.encoded(copy) + Self.encoded(events)
        for old in [Self.board, Self.run] { #expect(!text.contains(old.uuidString.lowercased())) }
        for id in oldIDs { #expect(!text.contains("\"\(id)\"")) }
    }

    @Test("an <island>#<block> anchor follows its island")
    func anchorsFollow() throws {
        let (snapshot, ledger) = try Self.source()
        let (copy, _) = BoardCopy.copy(snapshot: snapshot, ledger: ledger, to: UUID())
        let island = try #require(copy.objects.first { $0.kind == .island })
        let edge = try #require(copy.objects.first { $0.kind == .edge })
        #expect(edge.edge?.from == island.id + "#block-2")
        #expect(edge.edge?.to == copy.objects.first { $0.kind == .note }?.id)
    }

    @Test("the source is unchanged")
    func sourceUnchanged() throws {
        let (snapshot, ledger) = try Self.source()
        let before = (snapshot, ledger)
        _ = BoardCopy.copy(snapshot: snapshot, ledger: ledger, to: UUID())
        #expect(snapshot == before.0 && ledger == before.1)
    }
}
