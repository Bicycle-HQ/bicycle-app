import Foundation
import Testing
import Base
import Stage
import AssemblyCore
import CanvasAssembly

/// Phase 7b: the Mac's boards on Bicycle Cloud (`HostBoardSync` over `MacBoardSyncHost`), against the fake
/// cloud the engine's board tests use.
@Suite("Board cloud sync: Mac boards in the web's snapshot shape", .serialized)
@MainActor
struct BoardCloudSyncTests {
    typealias Cloud = CoreBoardsParityTests.FakeCloud

    static let macBoard = UUID(uuidString: "3AC00000-0000-4000-8000-0000000000A1")!
    static let webBoard = UUID(uuidString: "B0A4D000-0000-4000-8000-00000000000B")!
    nonisolated static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/board-sync/web-board.json")

    /// The Mac's board list and journal, in memory.
    @MainActor
    final class FakeMac {
        var boards: [Board] = []
        var journal: [JournalEvent] = []
        var nextID: Int64

        init(firstID: Int64) { nextID = firstID }

        lazy var host = MacBoardSyncHost(.init(
            boards: { [unowned self] in boards },
            events: { [unowned self] id in journal.filter { $0.boardID == id } },
            openObjects: { _ in nil },
            append: { [unowned self] event in
                nextID += 1
                var recorded = event
                recorded.id = nextID
                journal.append(recorded)
                return nextID
            },
            adopt: { [unowned self] board in
                guard !boards.contains(where: { $0.id == board.id }) else { return false }
                boards.append(board)
                return true
            },
            fallbackName: { "Cosmic Otter" },
            now: { BoardCloudSyncTests.now }))

        @discardableResult
        func append(_ board: Board, _ kind: JournalEvent.Kind, at: Date = BoardCloudSyncTests.now) -> Int64 {
            nextID += 1
            journal.append(JournalEvent(id: nextID, at: at, sessionID: board.sessionID, boardID: board.id, kind: kind))
            return nextID
        }

        func objects(_ id: UUID) -> [String: CanvasObject] {
            CanvasReplay.state(from: journal.filter { $0.boardID == id }).objects
        }

        /// The conversation as the Mac's transcript reads it: spoken revisions folded into the first row.
        func turns(_ id: UUID) -> [String] {
            var turns: [(spoken: UUID?, line: String)] = []
            for event in journal where event.boardID == id {
                switch event.kind {
                case let .turn(speaker, text, _):
                    turns.append((nil, "\(speaker.rawValue): \(text)"))
                case let .spokenUserTurn(spoken, text):
                    if let index = turns.firstIndex(where: { $0.spoken == spoken }) {
                        turns[index].line = "user: \(text)"
                    } else {
                        turns.append((spoken, "user: \(text)"))
                    }
                default:
                    continue
                }
            }
            return turns.map(\.line)
        }
    }

    static func sync(_ mac: FakeMac, _ cloud: Cloud) -> HostBoardSync {
        let sync = HostBoardSync(cloud: CloudBoardStore(http: cloud, base: { "https://cloud.test" }),
                                 books: MemoryBlobStore(), host: mac.host)
        sync.autosave = false
        return sync
    }

    static func created(_ object: CanvasObject, on board: Board) -> JournalEvent.Kind {
        let json = String(decoding: (try? JSONEncoder().encode(object)) ?? Data(), as: UTF8.self)
        return .canvasObjectCreated(CanvasEventPayload(objectID: object.id, objectJSON: json,
                                                       revision: object.revision, author: object.author.rawValue))
    }

    static func updated(_ object: CanvasObject) -> JournalEvent.Kind {
        let json = String(decoding: (try? JSONEncoder().encode(object)) ?? Data(), as: UTF8.self)
        return .canvasObjectUpdated(CanvasEventPayload(objectID: object.id, objectJSON: json,
                                                       revision: object.revision, author: object.author.rawValue))
    }

    @Test("a Mac board pushed, then pulled into a fresh Mac, round-trips: name, canvas, turns")
    func macRoundTrip() async throws {
        let cloud = Cloud()
        let first = FakeMac(firstID: 100)
        let board = Board(id: Self.macBoard, name: "Heaps", cwd: "/tmp/repo",
                          target: .headless(agent: .claude, sessionID: UUID()), createdAt: Self.now.addingTimeInterval(-600))
        first.boards = [board]
        var island = CanvasObject(id: "island-heap", kind: .island,
                                  frame: BoardRect(x: 10, y: 20, width: 400, height: 300), label: "Heap",
                                  revision: 1, author: .model,
                                  island: .init(minimized: false, islandType: "openui"))
        first.append(board, .turn(speaker: .user, text: "How does a heap work?"), at: Self.now.addingTimeInterval(-60))
        first.append(board, Self.created(island, on: board))
        island.label = "Binary heap"
        island.revision = 2
        first.append(board, Self.updated(island))
        first.append(board, .turn(speaker: .canvas, text: "A tree where each parent beats its children.",
                                  islands: ["island-heap"]), at: Self.now.addingTimeInterval(-30))

        let push = Self.sync(first, cloud)
        push.changed(Self.macBoard)
        await push.flush()

        let path = "/v1/boards/\(Self.macBoard.uuidString)"
        #expect(cloud.requests.map { "\($0.method) \($0.path.dropFirst(path.count))" } == ["PUT ", "POST /ledger"])
        #expect(cloud.requests.first?.ifMatch == nil, "the first PUT creates the board")
        #expect(cloud.ledgers[Self.macBoard.uuidString]?.count == 2, "only the turn rows go on the ledger")
        let stored = try #require(cloud.boards[Self.macBoard.uuidString])
        #expect(stored.title == "Heaps")
        let sent = try JSONDecoder().decode(BoardSnapshot.self, from: JSONEncoder().encode(stored.snapshot))
        #expect(sent.objects == [island], "the canvas goes up folded, as the web's snapshot holds it")
        #expect(sent.titledByPerson, "a name the person kept is theirs on the web too")
        #expect(await push.book(Self.macBoard)?.cloudRevision == 1)

        // A fresh Mac pulls it.
        let second = FakeMac(firstID: 5000)
        let pull = Self.sync(second, cloud)
        #expect(await pull.pullMissing() == [Self.macBoard])
        let pulled = try #require(second.boards.first)
        #expect(pulled.id == Self.macBoard)
        #expect(pulled.name == "Heaps")
        #expect(!pulled.autoNamed)
        #expect(pulled.cwd == "", "a folder is the Mac's own; it is not sent")
        #expect(second.objects(Self.macBoard) == first.objects(Self.macBoard))
        #expect(second.turns(Self.macBoard) == first.turns(Self.macBoard))
        #expect(second.journal.allSatisfy { $0.sessionID == pulled.sessionID }, "rows re-scoped to the new board's session")
        #expect(await pull.pullMissing().isEmpty, "a second pull adds nothing")
        #expect(second.boards.count == 1)
        #expect(await push.pullMissing().isEmpty, "the first Mac has it already")

        // The second Mac talks on it: only the new row goes up, over the cloud's revision.
        second.append(pulled, .turn(speaker: .user, text: "And a min-heap?"))
        let before = cloud.requests.count
        pull.changed(Self.macBoard)
        await pull.flush()
        let after = Array(cloud.requests.dropFirst(before))
        #expect(after.map(\.method) == ["PUT", "POST"])
        #expect(after.first?.ifMatch == "\"1\"")
        #expect(cloud.ledgers[Self.macBoard.uuidString]?.count == 3)
        #expect(await pull.book(Self.macBoard)?.cloudRevision == 2)
    }

    @Test("a board the web saved (the fixture) opens on the Mac, and the Mac's next push keeps its shape")
    func webSnapshotOpensOnMac() async throws {
        let cloud = Cloud()
        let data = try Data(contentsOf: Self.fixture)
        guard case let .object(root) = try JSONDecoder().decode(JSONValue.self, from: data),
              case let .object(remote)? = root["board"], case let .array(ledger)? = root["ledger"],
              let snapshot = remote["snapshot"] else {
            Issue.record("fixture does not read")
            return
        }
        cloud.boards[Self.webBoard.uuidString] = .init(title: "How TCP connects", revision: 4,
                                                        updatedAt: "2026-11-18T10:04:05.120000+00:00",
                                                        snapshot: snapshot)
        cloud.ledgers[Self.webBoard.uuidString] = ledger

        let mac = FakeMac(firstID: 700)
        let sync = Self.sync(mac, cloud)
        #expect(await sync.pullMissing() == [Self.webBoard])
        let board = try #require(mac.boards.first)
        #expect(board.name == "How TCP connects")
        #expect(board.autoNamed, "the core named it, not the person: the Mac may name it better")
        #expect(board.updatedAt == BoardTime.date("2026-11-18T10:04:05.120Z"))
        let objects = mac.objects(Self.webBoard)
        #expect(objects.keys.sorted() == ["island-handshake", "note-1"])
        #expect(objects["island-handshake"]?.label == "TCP handshake")
        #expect(objects["island-handshake"]?.island?.islandType == "openui")
        #expect(objects["island-handshake"]?.frame == BoardRect(x: 120, y: 80, width: 480, height: 360))
        #expect(mac.turns(Self.webBoard) == ["user: How does TCP connect?",
                                             "canvas: With a three-way handshake: SYN, SYN-ACK, ACK."])
        let book = try #require(await sync.book(Self.webBoard))
        #expect(book.cloudRevision == 4)

        // The Mac's next push replaces revision 4 and sends only its own new row.
        mac.append(board, .turn(speaker: .user, text: "What if the ACK is lost?"))
        sync.changed(Self.webBoard)
        await sync.flush()
        let put = try #require(cloud.requests.last(where: { $0.method == "PUT" }))
        #expect(put.ifMatch == "\"4\"")
        let body = try JSONDecoder().decode(JSONValue.self, from: Data(put.body.utf8))
        guard case let .object(fields) = body, let sentJSON = fields["snapshot"] else {
            Issue.record("PUT body has no snapshot")
            return
        }
        let sent = try JSONDecoder().decode(BoardSnapshot.self, from: JSONEncoder().encode(sentJSON))
        let original = try JSONDecoder().decode(BoardSnapshot.self, from: JSONEncoder().encode(snapshot))
        #expect(sent.objects == original.objects, "the web's objects go back as they came")
        #expect(sent.title == original.title)
        #expect(!sent.titledByPerson)
        #expect(cloud.ledgers[Self.webBoard.uuidString]?.count == 4)
        #expect(cloud.boards[Self.webBoard.uuidString]?.revision == 5)
    }
}
