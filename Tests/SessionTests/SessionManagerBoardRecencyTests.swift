import Foundation
import Testing
@testable import Base
@testable import Work
@testable import TestSupport

// A board's last activity, which orders the sidebar, and the folder's own
// "+": a new board in a folder that already has some.

@MainActor
@Suite("SessionManager — board recency")
struct SessionManagerBoardRecencyTests {

    private func scratchDirectory(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func headless() -> Board.Target { .headless(agent: .claude, sessionID: UUID()) }

    @Test("a board saved before updatedAt existed decodes, and its last activity is its creation")
    func oldBoardDecodes() throws {
        let created = Date(timeIntervalSince1970: 1_800_000_000)
        let encoded = try JSONEncoder().encode(Board(name: "old", cwd: "/r", target: headless(), createdAt: created))
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "updatedAt")
        let board = try JSONDecoder().decode(Board.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(board.updatedAt == nil)
        #expect(board.lastActivity == created)
    }

    @Test("touching a board records the time and saves it")
    func touchPersists() throws {
        let store = BoardStore(directory: try scratchDirectory("activity"))
        let manager = SessionManager(boardStore: store)
        let board = manager.createBoard(name: "b", cwd: "", target: headless())
        let at = board.createdAt.addingTimeInterval(600)
        manager.touch(boardID: board.id, at: at)
        #expect(manager.boards.first?.updatedAt == at)
        #expect(try store.loadAll().first?.updatedAt == at)
    }

    @Test("touches within a minute of the last are dropped, so canvas edits do not write per keystroke")
    func touchThrottles() throws {
        let store = BoardStore(directory: try scratchDirectory("activity"))
        let manager = SessionManager(boardStore: store)
        let board = manager.createBoard(name: "b", cwd: "", target: headless())
        let first = board.createdAt.addingTimeInterval(600)
        manager.touch(boardID: board.id, at: first)
        manager.touch(boardID: board.id, at: first.addingTimeInterval(30))
        #expect(manager.boards.first?.updatedAt == first)
        manager.touch(boardID: board.id, at: first.addingTimeInterval(61))
        #expect(manager.boards.first?.updatedAt == first.addingTimeInterval(61))
        #expect(try store.loadAll().first?.updatedAt == first.addingTimeInterval(61))
    }

    @Test("a new board in a folder gets a fun name, may be renamed automatically, and opens")
    func createInFolder() throws {
        let folder = try scratchDirectory("my-app")
        let manager = SessionManager(boardStore: BoardStore(directory: try scratchDirectory("activity")))
        let first = manager.createBoard(name: "first", cwd: folder.path, target: headless())
        let second = manager.createBoard(inFolder: folder.path, agent: .claude)
        #expect(manager.boards.map(\.id) == [first.id, second.id])
        #expect(second.cwd == folder.path)
        #expect(BoardFunName.isFunName(second.name))
        #expect(second.autoNamed)
        #expect(manager.selectedSessionID == second.id.uuidString)
    }
}
